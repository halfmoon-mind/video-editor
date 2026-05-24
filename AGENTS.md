LANGUAGE
- Always respond to me in Korean.
- Write code comments, commit messages, and app user-facing strings in English unless a repo instructs otherwise.

WORKFLOW
- After finishing code changes, run an app build before the final response so build issues are caught early.

APP RELEASE BUILD
- To update the packaged macOS app, run `swift build -c release`.
- Copy the release executable into `dist/VideoEditor.app/Contents/MacOS/VideoEditorMac`:
  `install -m 755 .build/arm64-apple-macosx/release/VideoEditorMac dist/VideoEditor.app/Contents/MacOS/VideoEditorMac`
- Refresh the app metadata:
  `cp -f Packaging/Info.plist dist/VideoEditor.app/Contents/Info.plist`
- Refresh bundled resources:
  `ditto .build/arm64-apple-macosx/release/VideoEditor_VideoEditorMac.bundle dist/VideoEditor.app/Contents/Resources/VideoEditor_VideoEditorMac.bundle`
- Re-sign the app after replacing bundle contents:
  `codesign --force --deep --sign - dist/VideoEditor.app`
- Verify the final bundle before reporting success:
  `codesign --verify --deep --strict --verbose=2 dist/VideoEditor.app`
  `plutil -lint dist/VideoEditor.app/Contents/Info.plist`
