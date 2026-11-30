import { WorkflowEntrypoint } from 'cloudflare:workers';
import { handleRequest, processRecording } from './pipeline.mjs';

export default { fetch: handleRequest };

export class ProcessRecording extends WorkflowEntrypoint {
  async run(event, step) {
    await processRecording(event.payload, this.env, step);
  }
}
