# Development

## iPhone app

Open `RambleJourney.xcodeproj` and select the shared **RambleJourney** scheme. The project builds with Xcode 26.3 and the iOS 26.2 SDK. To run on iPhone, select a signing team for the app and the Live Activity target. If you change the app's bundle identifier, keep the extension's identifier under the same prefix.

To enable transcription in a personal Debug build, put the Beijing-region DashScope API key on a single line in the gitignored `App/.env.dashscope` before running the app from Xcode. The build copies this key into the Debug app bundle for temporary audio upload, Fun-ASR and Qwen. Keep that build private because the key is readable from the bundle. Release builds omit the key. A build without a key supports local recording and playback.

The app bundles `App/DefaultEditingPrompt.txt`. Edit the Prompt and glossary in the app's settings. Prompt changes are saved as you type, and each Qwen request reads the current Prompt. An empty Prompt stops refinement and keeps the raw transcript. You can refine an existing raw transcript again using the current text.

## Direct processing

When you end a recording, iOS can grant a continued processing task. The app uploads the file to DashScope temporary storage using a short-lived upload policy, submits the private temporary URL to Fun-ASR, and sends the finished text to Qwen when the Prompt is nonempty. Audio, drafts and processing checkpoints are kept on the phone. DashScope expires the temporary audio after 48 hours. [Apple background processing](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados) · [DashScope temporary files](https://help.aliyun.com/zh/model-studio/get-temporary-file-url/)

The saved task ID lets the app query the same Fun-ASR job after it resumes. If a paid request was interrupted before the result was saved, the app pauses that run and asks before retrying. Completed edit chunks and measured usage stay recorded. Cost estimates use reported speech duration and per-call usage at published Beijing-region list prices. [Fun-ASR pricing](https://help.aliyun.com/zh/model-studio/model-pricing) · [Qwen3.7-Plus pricing](https://help.aliyun.com/zh/model-studio/qwen3-7-plus)

`Server/` retains the initial Cloudflare workflow for comparison. To try the original end-to-end Cloudflare path, use the matching app and deployment instructions at commit `c4cbd79`.

## Local checks

```sh
swift test
xcodebuild -project RambleJourney.xcodeproj -scheme RambleJourney \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

On iPhone 17, test an approximately 20-minute recording on your regular network. Lock the phone as soon as you stop recording and verify the time to the raw and edited drafts. Repeat with a one-hour recording and with a disconnect during processing. Once an ASR task has been submitted, reopen the app after an interruption and check that it resumes the same job.
