# Development

## iPhone app

Open `RambleJourney.xcodeproj` and select the shared **RambleJourney** scheme. The project builds with Xcode 26.3 and the iOS 26.2 SDK. To run on iPhone, select a signing team for both the app and the Live Activity target. If you change the app's bundle identifier, keep the extension's identifier under the same prefix.

The app can record, rename and replay audio immediately. The settings page enables transcription once it has your Worker HTTPS origin and access token. Enter the editing Prompt and optional glossary there. With an empty Prompt, new recordings produce the raw transcript. The project starts with an empty personal library and settings.

## Cloudflare Worker

The Worker uses a private R2 bucket and Workflows. In `Server/`, authenticate Wrangler against your own Cloudflare account, then run:

```sh
npx wrangler r2 bucket create ramble-journey-private
npx wrangler deploy
npx wrangler secret put DASHSCOPE_API_KEY
npx wrangler secret put APP_ACCESS_TOKEN
```

Create a Beijing-region DashScope key that can call both Fun-ASR and Qwen. Create a separate random app access token, for example with `openssl rand -hex 32`. Enter the resulting Worker HTTPS origin and the app access token in the iPhone app. Use a direct HTTPS origin with no redirects. If you change the bucket name, update `Server/wrangler.toml` before deployment.

The Worker authorizes app requests with the bearer token. It stages the audio in R2 and grants Fun-ASR temporary access through a signed URL. The app keeps its own copy of all audio. The Worker keeps transcripts and cost records in R2 and removes staged audio when the job finishes.

Cost estimates use Fun-ASR speech duration and Qwen per-call usage at published Beijing-region list prices. The billing console reflects actual discounts, quotas and charges. [Fun-ASR and Model Studio pricing](https://help.aliyun.com/zh/model-studio/model-pricing) · [Qwen3.7-Plus pricing](https://help.aliyun.com/zh/model-studio/qwen3-7-plus)

## Local checks

```sh
node --test Server/pipeline.test.mjs
xcodebuild -project RambleJourney.xcodeproj -scheme RambleJourney \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

The backend tests exercise signed media retrieval, duplicate uploads, ASR and refinement accounting, editing failure and re-refinement. Use the phone for the lock-screen and headset checks in [SPEC.md](SPEC.md).
