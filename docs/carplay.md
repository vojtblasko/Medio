# CarPlay audio

Medio uses native CarPlay templates and shares the iPhone playback engine, system Now Playing metadata and remote commands. The Library tab browses device albums, artists and songs; Servers browses server folders with pagination; Queue opens the existing audio queue. Video files are excluded from CarPlay.

Apple must approve the app’s CarPlay audio entitlement and the signing profile must include it. After approval, select `Resources/Medio-CarPlay.entitlements` as the app target’s Code Signing Entitlements file. The default `Resources/Medio.entitlements` keeps ordinary device builds working before that approval. Scene registration and the CarPlay delegate are already included.

Request: https://developer.apple.com/documentation/carplay/requesting-carplay-entitlements

The integration compiles against the installed SDK. Testing on a real head unit and CarPlay Simulator connection is still required with CarPlay signing enabled.
