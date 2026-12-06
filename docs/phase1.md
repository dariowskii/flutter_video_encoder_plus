# Fase 1: encoder via FFI (stato)

Data: 2026-12-06. ABI C v2 (`native/include/vep.h`).

## 1. Cosa c'è

| Backend | Stato | Verifica |
|---|---|---|
| Apple (`vep_apple.m`) | ✅ AVAssetWriter, H.264/HEVC, MP4/MOV, BT.709/BT.601 | 18 test `dart test` su macOS (ffprobe/ffmpeg): durata, PTS, hold, colori, cancel, HEVC in MOV, errori. iPhone: passo `encoded` del benchmark. |
| Android (`vep_android.c`) | ✅ NDK MediaCodec + MediaMuxer, input Surface + EGL, API 26+ | Smoke su emulatore Android 17 (`--dart-define=SMOKE=true`), file estratti con `run-as` e controllati con ffprobe/ffmpeg sul Mac. |
| Altri | `VEP_E_UNSUPPORTED` | — |

API Dart: `VideoEncoder.open` → `addFrame(rgba, at:)` → `finish(end:)` / `cancel()`.

- `addFrame` copia il frame in uno slot nativo e ritorna. Quando gli slot sono pieni, aspetta l'evento `SLOT_FREE`: questa è la backpressure.
- L'encoder gira su un thread suo: una coda seriale GCD su Apple, un pthread con il contesto EGL su Android.

## 2. Risultati della smoke su Android (emulatore)

| File | Atteso | Ottenuto |
|---|---|---|
| 150 frame a 30 fps, 320×240 | 150 pacchetti, 5,000 s, 30/1 | ✅ identico |
| Rosso/verde/blu a 0/1/2 s, fine a 5 s, 1080×1920 e 1080×1350 | PTS `0, 1, 2, 3.5`, durata 5 s | ✅ identico, stessi PTS di Apple |
| Colori al centro | ff0000 / 00ff00 / 0000ff | fd0000 / 00fe00 / 0000fa |
| Metà alta bianca, metà bassa nera | niente immagine capovolta | ✅ |
| Tag colore | bt709 / tv | ✅ |
| `cancel()` | nessun file | ✅ |
| Profilo Main (`smoke_main.mp4`) | Main | ✅ Main |

**Profilo:** sull'emulatore, chiedendo High esce `Constrained Baseline`. Chiedendo Main esce `Main` (file `smoke_main.mp4`), quindi la chiave `profile` arriva all'encoder. È l'encoder software `c2.android.avc.encoder` a non offrire High, e invece di rifiutare ripiega in silenzio. È una differenza di contratto rispetto ad Apple, dove `canApplyOutputSettings` rifiuta con `unsupported`. L'NDK non espone le capability dei codec sotto API 36, quindi per ora Android degrada senza errore. Va verificato su un dispositivo con encoder hardware.

## 3. Ultimo frame tenuto: verificato

Né AVAssetWriter né MediaMuxer allungano l'ultimo campione fino a fine sessione: gli danno la durata dell'intervallo precedente. `endSessionAtSourceTime` da solo non basta.

Entrambi i backend usano lo stesso rimedio: se l'intervallo finale è diverso dall'ultimo, ridisegnano l'ultimo frame a metà dell'intervallo (`last + gap/2`). Due campioni coprono così esattamente il tratto fino a `end`. Costa un frame codificato in più, non un frame per ogni tick fermo.

## 4. iPhone: passo `encoded` del benchmark

Il loop `encoded` fa render, readback e `addFrame` FFI di 150 frame, poi `finish()`. Scrive un MP4 H.264 High a 8 Mbit/s. Il file finito è incluso nel tempo. Il loop `serial` invece manda ogni frame su un method channel a uno stub che lo scarta e non codifica niente.

Profile, iOS 27.2.1, `SKIP_SYNC`. Dati in `benchmark/results/2026-12-06-iphone-ios27-profile-encode.jsonl`.

| Caso | serial (channel, niente encode) | **encoded (FFI + encode vero)** | file |
|---|---|---|---|
| 1080×1920 | 1.402 ms | **1.423 ms** (9,5 ms/frame) | 2,2 MB |
| 1080×1350 | 1.250 ms | **1.106 ms** (7,4 ms/frame) | 2,4 MB |

Codificare davvero costa quanto mandare i byte a uno stub che li butta: l'encoder si sovrappone quasi tutto al readback.

A 1080×1920 restano ~2 ms per frame sopra il minimo stimato (readback 6,8 + paint/toImage 0,4 + copia 0,3 ≈ 7,5 ms). Le cause possibili sono due: lo slot che aspetta l'encoder o la contesa sulla GPU. Il ritmo dell'encoder da solo non è stato misurato: 9,5 ms/frame è il ritmo dell'intero loop. Da indagare con più slot e una misura dell'attesa su `SLOT_FREE`.

## 4b. Migrazione di OnSight

Branch `feature/video-encoder-plus` di onsight-app, commit `2979076c`, solo locale.

- L'export del video dei goal usa `VideoEncoder`, con dipendenza git fissata a `86b9ac5`.
- Rimossi i due encoder dell'app (`GoalVideoEncoder.swift`, `GoalVideoEncoder.kt`) e il channel `onsight/goal_video`.
- `minSdk` dell'app portato da 24 a 26.
- Verifiche fatte:
  - export dal vero `GoalShareExporter` sull'emulatore Android: story 1080×1920 e post 1080×1350, 150 frame, 5,000 s, immagini corrette;
  - build iOS per simulatore con il framework incluso;
  - 928 test dell'app verdi.
- Il video sul simulatore iOS non l'ho esportato, per non sostituire l'app installata.
- **Da tenere d'occhio:** il vecchio encoder Kotlin, se `configure` falliva, riprovava con larghezza e altezza arrotondate a 16. Qui manca: 1080 non è multiplo di 16. L'emulatore accetta 1080×1350 e 1080×1920, ma qualche encoder hardware potrebbe rifiutarli. Da verificare su un Android reale; in caso, si aggiunge il padding.

## 5. Limiti e rimandi

- **Android minimo API 26** (decisione di Dario, 2026-12-06). Il percorso ByteBuffer + libyuv per API 24-25 non si fa. Sotto API 26 `VideoEncoder.open` dà `unsupported`, e l'app di esempio ha `minSdk = 26`. I simboli API 26 sono weak e ogni uso è protetto da `__builtin_available`, con `-Werror=unguarded-availability`. La `.so` è compilata per API 24 (nota `.note.android.ident`) e `llvm-readelf --dyn-syms` mostra `AMediaCodec_createInputSurface` e `AMediaCodec_signalEndOfInputStream` come `WEAK`. Così un'app con `minSdk` più basso carica comunque la libreria e riceve un errore chiaro invece di un crash al caricamento (non verificato su un dispositivo API 24 reale). libyuv resta solo un'opzione futura come fallback per i driver EGL difettosi.
- **Android:** solo MP4 (MOV dà `unsupported`). Le dimensioni devono essere accettate dall'encoder: non c'è ancora padding a 16.
- Nessun test su Android reale, né Qualcomm né altri SoC.
- Audio, API a timeline/manifest e plugin Flutter `flutter_video_encoder_plus` sono previsti nelle fasi successive.

## 6. Come rifare la verifica

```sh
# macOS: test end-to-end dell'encoder Apple
cd packages/video_encoder_plus && fvm dart test

# Android: smoke, poi estrazione dei file
cd packages/flutter_video_encoder_plus/example
fvm flutter build apk --debug --dart-define=SMOKE=true
adb install -r build/app/outputs/flutter-apk/app-debug.apk
adb shell monkey -p dev.dariowskii.video_encoder_benchmark -c android.intent.category.LAUNCHER 1
adb exec-out run-as dev.dariowskii.video_encoder_benchmark cat code_cache/smoke_150.mp4 > smoke_150.mp4
```
