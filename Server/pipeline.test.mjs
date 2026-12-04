import { test } from 'node:test';
import assert from 'node:assert/strict';
import { estimateEditing, handleRequest, processRecording, splitTranscript } from './pipeline.mjs';

const origin = 'https://ramble.example';
const id = '3c390b79-205c-4cb9-9c27-b2385539ed29';
const first = 'f3426d96-8c7c-4ccf-a5cf-61ea867c4a14';
const second = 'f7742263-af3d-4a27-927c-7c63557e5fb2';
const audio = Uint8Array.of(25, 65, 88, 41);
const usage = { prompt_tokens: 1_000, prompt_tokens_details: { cached_tokens: 400 }, completion_tokens: 200 };

function fakeEnvironment() {
  const data = new Map();
  const jobs = new Map();
  const env = {
    APP_ACCESS_TOKEN: 'test-access-token',
    DASHSCOPE_API_KEY: 'test-dashscope-key',
    DATA: {
      async head(key) { return data.has(key) ? { size: data.get(key).length } : null; },
      async get(key, options) {
        const stored = data.get(key);
        if (!stored) return null;
        const { offset, length } = options?.range ?? { offset: 0, length: stored.length };
        return { body: stored.slice(offset, offset + length), json: () => JSON.parse(new TextDecoder().decode(stored)) };
      },
      async put(key, body, options) {
        if (options?.onlyIf && data.has(key)) return null;
        data.set(key, new Uint8Array(await new Response(body).arrayBuffer()));
      },
      async delete(key) { data.delete(key); }
    },
    PROCESS_RECORDING: {
      async create({ id, params }) {
        if (jobs.has(id)) throw new Error('workflow.instance.already_exists');
        jobs.set(id, params);
      }
    }
  };
  return { env, data, jobs };
}

const step = { do: async (_label, options, work = options) => work(), sleep: async () => {} };

function request(run, env, { upload = false, refineOnly = false, prompt = '按我的写作习惯纠错', authorized = true } = {}) {
  const headers = {};
  if (authorized) headers.Authorization = 'Bearer ' + env.APP_ACCESS_TOKEN;
  const options = { headers };
  if (upload) {
    options.method = 'PUT';
    headers['Content-Type'] = refineOnly ? 'application/json' : 'audio/mp4';
    headers['X-Ramble-Settings'] = Buffer.from(JSON.stringify({ prompt, glossary: '林芮，她' })).toString('base64');
    options.body = refineOnly ? '{}' : audio;
    if (!refineOnly) headers['Content-Length'] = String(audio.length);
  }
  return new Request(origin + '/v1/recordings/' + id + '/runs/' + run, options);
}

function provider(env, { finishReason = 'stop', speechFields = { content_duration_in_milliseconds: 900_000 } } = {}) {
  const calls = [];
  return {
    calls,
    async fetch(url, options) {
      const path = new URL(url).pathname;
      calls.push(path);
      if (path.startsWith('/api/') || path.includes('/chat/')) {
        assert.equal(options.headers.Authorization, 'Bearer ' + env.DASHSCOPE_API_KEY);
      }
      if (path.endsWith('/asr/transcription')) {
        const submitted = JSON.parse(options.body);
        assert.equal(submitted.model, 'fun-asr');
        const mediaURL = submitted.input.file_urls[0];
        const invalid = await handleRequest(new Request(mediaURL.replace(/sig=[a-f0-9]+/, 'sig=bad')), env);
        assert.equal(invalid.status, 403);
        const head = await handleRequest(new Request(mediaURL, { method: 'HEAD' }), env);
        assert.equal(head.headers.get('Content-Length'), '4');
        const range = await handleRequest(new Request(mediaURL, { headers: { Range: 'bytes=1-2' } }), env);
        assert.equal(range.status, 206);
        assert.equal(range.headers.get('Content-Range'), 'bytes 1-2/4');
        assert.deepEqual(new Uint8Array(await range.arrayBuffer()), audio.slice(1, 3));
        return Response.json({ output: { task_id: 'mock-asr' } });
      }
      if (path.endsWith('/tasks/mock-asr')) return Response.json({ output: {
        task_status: 'SUCCEEDED', results: [{ subtask_status: 'SUCCEEDED', transcription_url: 'https://result.example/result.json' }]
      } });
      if (path === '/result.json') return Response.json({
        transcripts: [{ text: '林睿说他今天要出门。', ...speechFields }],
        properties: { original_duration_in_milliseconds: 1_200_000 }
      });
      const call = JSON.parse(options.body);
      assert.equal(call.model, 'qwen3.7-plus');
      assert.equal(call.enable_thinking, false);
      assert.match(call.messages[0].content, /林芮，她/);
      assert.equal(call.messages[1].content, '林睿说他今天要出门。');
      return Response.json({ usage, choices: [{ finish_reason: finishReason, message: { content: '林芮说她今天要出门。' } }] });
    }
  };
}

test('uses standard, cached and output token rates and preserves missing amounts', () => {
  assert.deepEqual(estimateEditing(usage), { model: 'qwen3.7-plus', micros: 2960, input: 1000, cached: 400, output: 200 });
  assert.equal(estimateEditing({ prompt_tokens: 300_000, completion_tokens: 100 }).micros, 1_802_400);
  assert.equal(estimateEditing(null), null);
});

test('splits long text without dropping characters or breaking Unicode pairs', () => {
  const text = '短句。' + '测试😀'.repeat(20);
  const chunks = splitTranscript(text, 11);
  assert.equal(chunks.join(''), text);
  assert(chunks.every(chunk => !/[\uD800-\uDBFF]$/u.test(chunk) && chunk.length <= 11));
});

test('a recording can be uploaded, fetched privately, edited and refined again without another ASR charge', async () => {
  const { env, data, jobs } = fakeEnvironment();
  const mock = provider(env);
  assert.equal((await handleRequest(request(first, env, { authorized: false }), env)).status, 401);
  for (let retries = 0; retries < 2; retries++) {
    assert.equal((await handleRequest(request(first, env, { upload: true }), env)).status, 202);
  }
  assert.equal(jobs.size, 1);
  await processRecording(jobs.get(first), env, step, mock.fetch);
  const initial = await (await handleRequest(request(first, env), env)).json();
  assert.equal(initial.status, 'ready');
  assert.equal(initial.raw, '林睿说他今天要出门。');
  assert.equal(initial.refined, '林芮说她今天要出门。');
  assert.deepEqual(initial.charges.map(item => item.micros), [198_000, 2960]);
  assert(!Array.from(data.keys()).some(key => key.startsWith('audio/')));

  assert.equal((await handleRequest(request(second, env, { upload: true, refineOnly: true }), env)).status, 202);
  await processRecording(jobs.get(second), env, step, mock.fetch);
  const refined = await (await handleRequest(request(second, env), env)).json();
  assert.deepEqual(refined.charges.map(item => item.model), ['qwen3.7-plus']);
  assert.equal(mock.calls.filter(path => path.endsWith('/asr/transcription')).length, 1);
});

test('a missing prompt produces only the raw transcript', async () => {
  const { env, jobs } = fakeEnvironment();
  const mock = provider(env);
  await handleRequest(request(first, env, { upload: true, prompt: '' }), env);
  await processRecording(jobs.get(first), env, step, mock.fetch);
  const result = await (await handleRequest(request(first, env), env)).json();
  assert.equal(result.status, 'ready');
  assert(result.raw);
  assert.equal(result.refined, null);
  assert.deepEqual(result.charges.map(item => item.model), ['fun-asr']);
});

test('Fun-ASR charges only reported speech, including a reported zero', async () => {
  const cases = [
    [{ content_duration: 900_000 }, 198_000],
    [{ content_duration_in_milliseconds: 0 }, 0],
    [{}, null],
    [{ content_duration_in_milliseconds: 'invalid', content_duration: -1 }, null],
  ];
  for (const [speechFields, expectedMicros] of cases) {
    const { env, jobs } = fakeEnvironment();
    const mock = provider(env, { speechFields });
    await handleRequest(request(first, env, { upload: true, prompt: '' }), env);
    await processRecording(jobs.get(first), env, step, mock.fetch);
    const result = await (await handleRequest(request(first, env), env)).json();
    assert.equal(result.status, 'ready');
    assert(result.raw);
    assert.equal(result.charges[0].micros, expectedMicros);
  }
});

test('an incomplete model response records its measured spend and retains the raw draft', async () => {
  const { env, jobs } = fakeEnvironment();
  const mock = provider(env, { finishReason: 'length' });
  await handleRequest(request(first, env, { upload: true }), env);
  await processRecording(jobs.get(first), env, step, mock.fetch);
  const result = await (await handleRequest(request(first, env), env)).json();
  assert.equal(result.status, 'failed');
  assert(result.raw);
  assert.equal(result.refined, null);
  assert.deepEqual(result.charges.map(item => item.micros), [198_000, 2960]);
});
