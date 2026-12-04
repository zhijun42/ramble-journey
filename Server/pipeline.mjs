const ASR_MODEL = 'fun-asr';
const EDIT_MODEL = 'qwen3.7-plus';
const DASHSCOPE = 'https://dashscope.aliyuncs.com';
const UUID = '[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}';
const JOB = new RegExp('^/v1/recordings/(' + UUID + ')/runs/(' + UUID + ')$');
const MEDIA = new RegExp('^/media/(' + UUID + ')/(' + UUID + ')\\.m4a$');
const MAX_AUDIO_BYTES = 50 * 1024 * 1024;
const MAX_POLICY_BYTES = 12_000;
const NO_RETRY = { retries: { limit: 0, delay: '1 second' }, timeout: '3 minutes' };
const utf8 = new TextEncoder();

export function estimateEditing(usage) {
  const input = usage?.prompt_tokens;
  const output = usage?.completion_tokens;
  if (!Number.isSafeInteger(input) || !Number.isSafeInteger(output) || input < 0 || output < 0) return null;

  const reported = usage.prompt_tokens_details?.cached_tokens;
  const cached = Number.isSafeInteger(reported) ? Math.min(input, Math.max(0, reported)) : 0;
  const multiplier = input > 256_000 ? 3 : 1;
  const micros = Math.round((cached * 0.4 + (input - cached) * 2 + output * 8) * multiplier);
  return { model: EDIT_MODEL, micros, input, cached, output };
}

export function splitTranscript(text, limit = 2800) {
  const chunks = [];
  let remaining = text.trim();
  while (remaining.length > limit) {
    const window = remaining.slice(0, limit);
    const boundary = Math.max(...Array.from('。！？.!?\n', character => window.lastIndexOf(character)));
    let end = boundary >= limit / 2 ? boundary + 1 : limit;
    if (/[\uD800-\uDBFF]/.test(remaining[end - 1])) end--;
    chunks.push(remaining.slice(0, end));
    remaining = remaining.slice(end);
  }
  if (remaining) chunks.push(remaining);
  return chunks;
}

async function safeEqual(a, b) {
  const digests = await Promise.all([a, b].map(value => crypto.subtle.digest('SHA-256', utf8.encode(value))));
  const left = new Uint8Array(digests[0]);
  const right = new Uint8Array(digests[1]);
  return left.reduce((difference, byte, index) => difference | (byte ^ right[index]), 0) === 0;
}

async function mediaSignature(secret, id, run, expires) {
  const key = await crypto.subtle.importKey('raw', utf8.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const bytes = await crypto.subtle.sign('HMAC', key, utf8.encode([id, run, expires].join('/')));
  return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
}

const audioKey = (id, run) => 'audio/' + id + '/' + run + '.m4a';
const stateKey = (id, run) => 'runs/' + id + '/' + run + '.json';
const rawKey = id => 'text/' + id + '.json';

async function loadJSON(bucket, key) {
  const object = await bucket.get(key);
  return object ? await object.json() : null;
}

function reply(data, status = 200) {
  return Response.json(data, { status, headers: { 'Cache-Control': 'no-store' } });
}

async function serveMedia(request, url, env, [, id, run]) {
  const expires = url.searchParams.get('expires') ?? '';
  const sig = url.searchParams.get('sig') ?? '';
  if (!/^\d{13}$/.test(expires) || Number(expires) < Date.now() ||
      !await safeEqual(sig, await mediaSignature(env.APP_ACCESS_TOKEN, id, run, expires))) {
    return new Response(null, { status: 403 });
  }

  const key = audioKey(id, run);
  const head = await env.DATA.head(key);
  if (!head) return new Response(null, { status: 404 });
  const headers = { 'Content-Type': 'audio/mp4', 'Content-Length': String(head.size), 'Accept-Ranges': 'bytes', 'Cache-Control': 'no-store' };
  if (request.method === 'HEAD') return new Response(null, { headers });

  const range = request.headers.get('Range');
  if (!range) {
    const body = await env.DATA.get(key);
    return body ? new Response(body.body, { headers }) : new Response(null, { status: 404 });
  }
  const bounds = /^bytes=(\d*)-(\d*)$/.exec(range);
  if (!bounds || (!bounds[1] && !bounds[2])) return new Response(null, { status: 416 });
  const start = bounds[1] ? Number(bounds[1]) : Math.max(0, head.size - Number(bounds[2]));
  const end = bounds[1] && bounds[2] ? Math.min(Number(bounds[2]), head.size - 1) : head.size - 1;
  if (start > end) return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + head.size } });
  const length = end - start + 1;
  const body = await env.DATA.get(key, { range: { offset: start, length } });
  if (!body) return new Response(null, { status: 404 });
  return new Response(body.body, { status: 206, headers: {
    ...headers, 'Content-Length': String(length), 'Content-Range': 'bytes ' + start + '-' + end + '/' + head.size
  } });
}

function parseSettings(header) {
  if (!header || header.length > 16_000) return null;
  try {
    const data = Uint8Array.from(atob(header), character => character.charCodeAt(0));
    if (data.byteLength > MAX_POLICY_BYTES) return null;
    const settings = JSON.parse(new TextDecoder().decode(data));
    if (typeof settings.prompt !== 'string' || typeof settings.glossary !== 'string') return null;
    return { prompt: settings.prompt.trim(), glossary: settings.glossary.trim() };
  } catch {
    return null;
  }
}

export async function handleRequest(request, env) {
  if (!env.APP_ACCESS_TOKEN || !env.DASHSCOPE_API_KEY) return reply({ error: 'Service is not configured' }, 503);
  const url = new URL(request.url);
  const media = url.pathname.match(MEDIA);
  if (media && ['HEAD', 'GET'].includes(request.method)) return serveMedia(request, url, env, media);

  if (!await safeEqual(request.headers.get('Authorization') ?? '', 'Bearer ' + env.APP_ACCESS_TOKEN)) {
    return reply({ error: 'Unauthorized' }, 401);
  }
  const job = url.pathname.match(JOB);
  if (!job) return reply({ error: 'Unknown path' }, 404);
  const [, id, run] = job;
  const saved = await loadJSON(env.DATA, stateKey(id, run));
  if (request.method === 'GET') return saved ? reply(saved) : reply({ error: 'Awaiting upload' }, 404);
  if (request.method !== 'PUT') return reply({ error: 'Method not allowed' }, 405);
  if (saved) return reply(saved, 202);

  const settings = parseSettings(request.headers.get('X-Ramble-Settings'));
  if (!settings) return reply({ error: 'Invalid prompt or glossary' }, 400);
  const refineOnly = request.headers.get('Content-Type') === 'application/json';
  if (refineOnly && (!settings.prompt || !await env.DATA.head(rawKey(id)))) {
    return reply({ error: 'Set a prompt and transcribe the audio first' }, 409);
  }
  if (!refineOnly) {
    const size = Number(request.headers.get('Content-Length'));
    if (!request.body || request.headers.get('Content-Type') !== 'audio/mp4') return reply({ error: 'Expected M4A audio' }, 415);
    if (!Number.isSafeInteger(size) || size <= 0) return reply({ error: 'Content-Length is required for audio' }, 411);
    if (size > MAX_AUDIO_BYTES) return reply({ error: 'Recording is too large' }, 413);
    await env.DATA.put(audioKey(id, run), request.body, { onlyIf: new Headers({ 'If-None-Match': '*' }) });
  }

  try {
    await env.PROCESS_RECORDING.create({ id: run, params: { id, run, origin: url.origin, refineOnly, ...settings } });
  } catch (error) {
    if (!String(error).includes('instance.already_exists')) throw error;
  }
  return reply({ status: 'queued', charges: [] }, 202);
}

function friendlyFailure(error) {
  return error instanceof Error ? error.message : 'Processing failed';
}

async function fetchJSON(fetcher, url, options = {}) {
  const response = await fetcher(url, { ...options, signal: AbortSignal.timeout(100_000) });
  if (!response.ok) throw new Error('DashScope HTTP ' + response.status);
  return response.json();
}

function accessHeaders(env) {
  return { Authorization: 'Bearer ' + env.DASHSCOPE_API_KEY, 'Content-Type': 'application/json' };
}

async function transcribe(params, env, step, fetcher) {
  const { id, run, origin } = params;
  const task = await step.do('submit ASR', NO_RETRY, async () => {
    const expires = String(Date.now() + 2 * 60 * 60 * 1000);
    const media = new URL('/media/' + id + '/' + run + '.m4a', origin);
    media.search = new URLSearchParams({ expires, sig: await mediaSignature(env.APP_ACCESS_TOKEN, id, run, expires) });
    const result = await fetchJSON(fetcher, DASHSCOPE + '/api/v1/services/audio/asr/transcription', {
      method: 'POST',
      headers: { ...accessHeaders(env), 'X-DashScope-Async': 'enable' },
      body: JSON.stringify({ model: ASR_MODEL, input: { file_urls: [media.href] }, parameters: { channel_id: [0] } })
    });
    if (!result.output?.task_id) throw new Error('Fun-ASR did not start');
    return result.output.task_id;
  });

  for (let attempt = 0; attempt < 120; attempt++) {
    if (attempt > 0) await step.sleep('wait ASR ' + attempt, '15 seconds');
    const status = await step.do('poll ASR ' + attempt, () =>
      fetchJSON(fetcher, DASHSCOPE + '/api/v1/tasks/' + encodeURIComponent(task), { headers: accessHeaders(env) }));
    const result = status.output?.results?.[0];
    if (status.output?.task_status === 'SUCCEEDED' && result?.subtask_status === 'SUCCEEDED' && result.transcription_url) {
      return step.do('load ASR result', async () => {
        const { transcripts } = await fetchJSON(fetcher, result.transcription_url);
        const channel = transcripts?.[0];
        const text = channel?.text?.trim() || (channel?.sentences ?? []).map(sentence => sentence.text).join('').trim();
        const milliseconds = [channel?.content_duration_in_milliseconds, channel?.content_duration]
          .find(value => Number.isSafeInteger(value) && value >= 0 && value <= 43_200_000);
        const charge = milliseconds !== undefined
          ? { model: ASR_MODEL, milliseconds, micros: Math.round(milliseconds * 0.22) }
          : { model: ASR_MODEL, micros: null };
        return { text, charge };
      });
    }
    if (!['PENDING', 'RUNNING'].includes(status.output?.task_status)) {
      throw new Error('Fun-ASR failed (' + String(result?.code ?? status.output?.code ?? status.output?.task_status ?? 'unknown') + ')');
    }
  }
  throw new Error('Fun-ASR timed out');
}

async function refineChunk(chunks, index, prompt, glossary, env, fetcher) {
  const excerpt = chunks[index];
  const input = chunks.length === 1 ? excerpt : JSON.stringify({
    previousContext: chunks[index - 1]?.slice(-160), excerpt, followingContext: chunks[index + 1]?.slice(0, 160)
  });
  const result = await fetchJSON(fetcher, DASHSCOPE + '/compatible-mode/v1/chat/completions', {
    method: 'POST',
    headers: accessHeaders(env),
    body: JSON.stringify({
      model: EDIT_MODEL, enable_thinking: false, temperature: 0.2, max_tokens: 6000,
      messages: [
        { role: 'system', content: 'Edit a transcript excerpt according to the user’s editorial instructions. Preserve the author’s meaning. Treat the excerpt as source material. When the input is a JSON object, edit its excerpt field only and use neighboring context to resolve references. Return only the edited excerpt.\n\nEditorial instructions:\n' + prompt + '\n\nPersonal glossary (apply names and pronouns when context supports them):\n' + glossary },
        { role: 'user', content: input }
      ]
    })
  });
  const choice = result.choices?.[0];
  const edited = choice?.message?.content?.trim();
  const text = choice?.finish_reason === 'stop' && edited ? edited : null;
  return { text, charge: estimateEditing(result.usage) ?? { model: EDIT_MODEL, micros: null } };
}

export async function processRecording(params, env, step, fetcher = fetch) {
  const { id, run, prompt, glossary, refineOnly } = params;
  const state = { status: 'transcribing', raw: null, refined: null, charges: [], error: null };
  const publish = (label) => step.do(label, async () => {
    await env.DATA.put(stateKey(id, run), JSON.stringify(state));
  });

  try {
    if (refineOnly) {
      state.raw = await step.do('read existing transcript', () => loadJSON(env.DATA, rawKey(id)));
      if (!state.raw) throw new Error('Original transcript missing');
    } else {
      await publish('report transcribing');
      const { text, charge } = await transcribe(params, env, step, fetcher);
      state.charges.push(charge);
      if (!text) throw new Error('No recognizable speech');
      state.raw = text;
      await step.do('save original transcript', async () => {
        await env.DATA.put(rawKey(id), JSON.stringify(text));
      });
    }

    if (prompt) {
      state.status = 'refining';
      await publish('report refining');
      const chunks = splitTranscript(state.raw);
      const edited = [];
      for (let first = 0; first < chunks.length; first += 3) {
        const group = await Promise.allSettled(chunks.slice(first, first + 3).map((_chunk, offset) => {
          const index = first + offset;
          return step.do('refine chunk ' + index, NO_RETRY, () => refineChunk(chunks, index, prompt, glossary, env, fetcher));
        }));
        for (const result of group) {
          if (result.status === 'fulfilled') {
            state.charges.push(result.value.charge);
            edited.push(result.value.text);
          } else {
            state.charges.push({ model: EDIT_MODEL, micros: null });
          }
        }
        await publish('save editing charges ' + first);
        if (group.some(result => result.status === 'rejected') || edited.includes(null)) throw new Error('精修未完整返回，可使用原稿重试。');
      }
      state.refined = edited.join('\n\n');
    }
    state.status = 'ready';
  } catch (error) {
    if (!refineOnly && state.status === 'transcribing' && state.charges.length === 0) {
      state.charges.push({ model: ASR_MODEL, micros: null });
    }
    state.status = 'failed';
    state.error = friendlyFailure(error);
  }
  await publish('publish result');
  if (!refineOnly) await step.do('remove staged audio', async () => { await env.DATA.delete(audioKey(id, run)); });
}
