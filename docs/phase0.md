# Fase 0: misure e spike dei build hooks

Data: 2026-12-06. Flutter 3.50.1, Dart 3.14.0.
Dati grezzi: `benchmark/results/*.jsonl`. App di misura: `packages/flutter_video_encoder_plus/example`.

> **Dispositivi reali:** c'è l'iPhone di Dario (iOS 27.2.1, profile). Manca ancora un Android reale. I numeri del simulatore (debug) e dell'emulatore servono solo a confrontare gli stadi tra loro.

## 1. Spike dei build hooks: esito

La libreria nativa di prova si trova in `packages/video_encoder_plus/native/`. La compila `hook/build.dart` tramite `native_toolchain_c` 0.19.6: in Objective-C su Apple, in C su Android.

| Target | Esito | Evidenza |
|---|---|---|
| macOS, Dart puro (`dart test`) | ✅ | Il hook compila l'ObjC. `VTCompressionSessionCreate` H.264 1080×1920 riesce da Dart puro, senza Flutter. |
| iOS device, `flutter build ios --release --no-codesign` | ✅ | `Runner.app/Frameworks/video_encoder_plus.framework` è arm64 e ha `MinimumOSVersion` 15.0. Collega Foundation, CoreMedia, CoreVideo, VideoToolbox e Accelerate. Nessun Podfile, nessun `Package.swift`. |
| **iPhone reale, iOS 27.2.1 (profile)** | ✅ | Firmato con lo sviluppo automatico (team OnSight, impostato con un `XCODE_XCCONFIG_FILE` locale e non committato). La libreria si carica e apre la sessione H.264 a 1080×1920 e 1080×1350. |
| Simulatore iOS 27.2 (debug) | ✅ | La libreria si carica e la sessione H.264 si apre. |
| macOS app (profile) | ✅ | Come sopra. |
| Emulatore Android 17 arm64 (release) | ✅ | La libreria C si carica e collega `libmediandk`. `AMediaCodec_createEncoderByType("video/avc")` riesce. Nessun file Gradle o CMake scritto a mano. |
| Archive firmato e upload su App Store Connect | ⏳ | Non verificato: serve un team di firma. È il prossimo controllo sul packaging iOS. |

**Conclusione: l'opzione C (FFI + build hooks) funziona.** Non serve il fallback all'opzione B.

## 2. Tempi per stadio (mediana, ms per frame)

Gli stadi misurati sono:

- `paint`: build, layout e paint dell'albero offscreen;
- `to_image`: `toImage`;
- `to_byte_data`: readback;
- `method_channel`: invio dei byte a uno stub nativo che li scarta;
- `ffi_copy` e `ffi_bgra`: copia via FFI in memoria nativa, semplice oppure con swizzle verso BGRA;
- `sync`: `toImageSync` + `toByteData` messi insieme.

1080×1920:

| Piattaforma | paint | to_image | to_byte_data | method_channel | ffi_copy | ffi_bgra | sync |
|---|---|---|---|---|---|---|---|
| **iPhone (profile)** | 0,17 | 0,21 | **7,51** | 2,42 | 0,30 | 0,38 | 6,40 |
| macOS M5 (profile) | 0,17 | 0,23 | **5,68** | 2,41 | 0,17 | 0,16 | 5,84 |
| Simulatore iOS (debug) | 1,05 | 0,56 | **6,83** | 2,14 | 0,23 | 0,18 | 7,26 |
| Emulatore Android (Skia, release) | 0,17 | **53,81** | 3,34 | 10,86 | 0,22 | 0,15 | 63,34 |

1080×1350:

| Piattaforma | paint | to_image | to_byte_data | method_channel | ffi_copy | ffi_bgra | sync |
|---|---|---|---|---|---|---|---|
| **iPhone (profile)** | 0,17 | 0,18 | **6,13** | 2,30 | 0,27 | 0,29 | 6,77 |
| macOS M5 (profile) | 0,16 | 0,26 | **4,29** | 2,07 | 0,12 | 0,10 | 4,54 |
| Simulatore iOS (debug) | 0,91 | 0,56 | **7,36** | 1,81 | 0,18 | 0,13 | 8,33 |
| Emulatore Android (Skia, release) | 0,17 | **38,20** | 2,22 | 9,59 | 0,15 | 0,11 | 56,69 |

Loop completo di 150 frame, in wall time. La colonna "serial" usa un `await` sull'invio a ogni frame. La colonna "pipelined" tiene al massimo 2 invii in volo.

| Piattaforma | 1080×1920 serial | pipelined | 1080×1350 serial | pipelined |
|---|---|---|---|---|
| **iPhone** | 1.503 | 1.762 | 1.251 | 1.251 |
| macOS M5 | 1.317 | 1.261 (−4%) | 1.059 | 969 (−8%) |
| Simulatore iOS (debug) | 3.358 | 3.979 | 2.043 | 1.574 |
| Emulatore Android | 10.609 | 10.087 (−5%) | 8.378 | 7.715 (−8%) |

## 3. Cosa dicono i numeri

**Sull'iPhone a 1080×1920** un frame costa ~10 ms senza encoder:

| Voce | Tempo | Quota |
|---|---|---|
| Readback | 7,5 ms | 75% |
| Method channel | 2,4 ms | 24% |
| Paint + `toImage` | 0,4 ms | — |
| Copia FFI (con swizzle BGRA) | 0,3-0,4 ms | — |

La copia FFI costa 6-8 volte meno del channel. Con FFI e l'encoder su un thread nativo, il frame dovrebbe scendere a ~8,3 ms: circa 1,25 s per 150 frame invece di ~1,5 s più l'attesa dell'encoder. È una stima: il tempo dell'encoder si misura nella Fase 1.

1. **La rasterizzazione + readback domina** e nessuna architettura la elimina. Su Apple pesa nello stadio `to_byte_data` (il raster avviene lì), sull'emulatore Android in `to_image`. Sul Mac sono 5,7 ms su ~8,5 ms per frame. Questo conferma il sospetto della proposta: il channel non è il costo principale.
2. **Il method channel pesa comunque**: sul Mac il 25-30% del frame (2,4 ms) e sull'emulatore 10,9 ms. **Una copia FFI costa da 10 a 70 volte meno** (0,15-0,23 ms), anche con la conversione in BGRA (vImage su Apple, C vettorizzato su Android). Passare da channel a FFI conviene: su un telefono vale stimare 2-10 ms in meno per frame, da confermare sui dispositivi.
3. **`toImageSync` non aiuta**: costa uguale o di più di `toImage` + `toByteData`. Si scarta.
4. **La pipeline con lo stub non guadagna quasi niente**: −4/−8% su Mac ed emulatore, nessun guadagno sull'iPhone (a 1080×1920 anzi peggiora). In Flutter 3.50 il thread UI e il platform thread coincidono, quindi l'handler del channel gira sullo stesso thread di Dart e non c'è vera sovrapposizione. Il guadagno vero arriverà solo quando il lavoro nativo (conversione + encoder) gira su un thread suo e la chiamata FFI ritorna subito. È esattamente il design del ring buffer con backpressure previsto per la Fase 1. I numeri del simulatore in debug sono rumorosi e non vanno letti come regressione.
5. **Crash di Impeller su OpenGL ES (emulatore).** Con Impeller su OpenGL ES, l'app va in SIGSEGV per null pointer dereference nel thread `1.raster` di `libflutter.so` durante i primi `toImage`/`toByteData` a 1080×1920. Succede anche senza `toImageSync`. Con Skia l'app gira fino in fondo. Il crash è nell'engine, non nella nostra libreria. Va verificato su un dispositivo reale, che di solito usa Impeller Vulkan. Se il crash si ripete, servono una riproduzione minima e una issue su flutter/flutter. È un rischio da tenere d'occhio, perché la cattura dei widget dipende da `toImage`.

## 4. Per chiudere la Fase 0

1. ~~iPhone reale~~ fatto. Collegare un Android reale e ripetere le misure in profile:
   - `cd packages/flutter_video_encoder_plus/example`
   - `fvm flutter run --profile -d <device>`
   - I risultati sono le righe `BENCH {...}` nel log e compaiono anche sullo schermo.
2. Su Android reale: verificare se il crash di Impeller si ripete.
3. Fare un archive iOS firmato con il team di Dario, per verificare l'XCFramework generato dai build hooks.
4. Fissare l'obiettivo della Fase 1 sui numeri del dispositivo. Proposta: il tempo totale ≈ `to_image` + `to_byte_data` + ≤1 ms per frame, cioè channel eliminato ed encoder sovrapposto.
