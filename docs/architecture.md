# flutter_video_encoder_plus: proposta di architettura

Data: 2026-12-06. Stato: approvata la struttura (vedi §9). Niente pubblicato su pub.dev.
Upstream analizzato: chipweinberger/flutter_quick_video_encoder @ `10cb8ab`, v1.7.2.

---

## 0. In breve

**Raccomandazione.**

1. **Non fare un fork GitHub. Crea una repo nuova** che riconosca l'upstream nel README e in `NOTICE`. Del codice upstream resta pochissimo: è archiviato e ha ~1.300 righe native con bug noti. Gli encoder di OnSight sono già migliori su ogni punto, e la licenza Unlicense permette qualsiasi riuso.
2. **Inverti la struttura proposta.** L'encoder non va in un plugin Flutter ma in un **pacchetto Dart puro che chiama il codice nativo via FFI**, compilato con i *build hooks* (stabili da Dart 3.10 / Flutter 3.38; qui c'è Flutter 3.50 / Dart 3.14). Il pacchetto Flutter diventa un sottile strato di cattura dei widget. Così:
   - sparisce il problema SwiftPM/CocoaPods: niente podspec, niente `Package.swift`, niente Gradle per il codice nativo;
   - lo stesso encoder gira anche dalla CLI Dart su macOS;
   - i frame passano con una sola copia nativa invece che con la serializzazione del method channel.
3. **All'inizio bastano 2 pacchetti, non 3.**
   - `video_encoder_plus`: Dart + FFI. Contiene API, timeline, pipeline e backend.
   - `flutter_video_encoder_plus`: cattura offscreen dei widget.
   - La CLI nasce come `bin/` dentro `video_encoder_plus` e diventa un pacchetto separato solo se cresce.
4. **Fase 0, prima di scrivere codice:** misurare ogni stadio su dispositivi reali. Il collo di bottiglia "byte sul channel" è un'ipotesi. È probabile che il costo maggiore sia la *readback* GPU (`toImage`/`toByteData`), che nessuna architettura elimina.

**La struttura di Dario ha senso?** Separare encoder e cattura Flutter: sì. Separare CLI e plugin Flutter come due mondi distinti: no. La divisione giusta è **encoder (Dart + nativo) / sorgente dei frame (Flutter, cartella, stdin)**. Plugin e CLI sono due *client* dello stesso encoder.

---

## 1. Analisi della repo originale

### 1.1 Stato e licenza

| Voce | Valore |
|---|---|
| Licenza | **Unlicense** (pubblico dominio). Fork, relicensing (MIT/BSD) e riuso senza obblighi sono tutti permessi. Citare l'upstream è cortesia, non obbligo. |
| Stato | **Archiviato** su GitHub. Ultimo push 2024-09-20 (v1.7.2). Nell'issue #13 l'autore scrive: "this package is actually no longer maintained". |
| Domanda | ~17.800 download/30 gg su pub.dev, 28 like, 28 stelle, 15 fork. La domanda c'è. |
| Issue aperte significative | #14 SwiftPM, #13 fallimento su device reale con `expectsMediaDataInRealTime = YES`, #8 crash con width/height dispari, #5 timestamp per frame (frame statici), #12 frame rate variabile. |
| Fork recenti | Solo patch minime: SwiftPM (Tomison-E), fix #13 (Hon758), versioni gradle (mrcendre, samg-hub, abhaybeetnoz-cyber). codeuxdesign aggiunge compositing e join con WAV (~800 righe aggiunte), fuori dal nostro scopo. **Nessuno ha rifatto il percorso dati.** |
| Dimensione | `lib/` 143 righe, iOS/macOS ObjC 606 (macOS è un symlink a iOS), Android Java 654. |

### 1.2 API

L'API è una classe statica singleton `FlutterQuickVideoEncoder` sul canale `flutter_quick_video_encoder/methods`:

- `setup(width, height, fps, videoBitrate, profileLevel, audioChannels, audioBitrate, sampleRate, filepath)`
- `appendVideoFrame(Uint8List rgba)`: frame RGBA 8 bit, `width*height*4` byte.
- `appendAudioFrame(Uint8List pcm)`: PCM s16le, **esattamente `sampleRate*channels*2/fps` byte per chiamata**, quindi l'audio è legato agli fps.
- `finish()`, `setLogLevel()`. Non c'è `cancel`.

Problemi strutturali:

- Lo stato è statico, quindi è possibile un solo encoder per processo e non è testabile.
- Il timing è implicito (`frameIdx/fps`), quindi niente durate variabili né frame tenuti.
- La conversione delle stringhe di `profileLevel` è fragile.

### 1.3 iOS/macOS (ObjC, AVAssetWriter)

- Il container è `AVFileTypeQuickTimeMovie`: **il file è un .mov anche se si chiama .mp4**.
- `expectsMediaDataInRealTime = YES` è sbagliato per il rendering offline: fa fallire i device reali (#13).
- Tutto gira **sul platform thread (main)**:
  - l'attesa di `readyForMoreMediaData` fa girare il run loop a passi di 0,1 s;
  - `finish` blocca il main thread con `dispatch_group_wait(..., FOREVER)`.
- **Un `CVPixelBufferCreate` per frame**, senza pool.
- Swizzle RGBA→BGRA con un **loop scalare pixel per pixel**.
- **Leak**: il `CMVideoFormatDescriptionRef` (video) e il `CMAudioFormatDescriptionRef` (audio) non vengono mai rilasciati sul percorso di successo.
- **Possibile use-after-free sull'audio**: il `CMBlockBuffer` punta ai byte di `NSData` con `kCFAllocatorNull` senza trattenerli. L'`NSData` muore quando torna il method call, ma l'encoder può leggere i byte dopo.
- Non c'è nessun tag colore (`AVVideoColorPropertiesKey`).

### 1.4 Android (Java, MediaCodec)

- **Ingresso ByteBuffer** `COLOR_FormatYUV420Flexible`.
- Conversione RGBA→I420 con **coefficienti BT.601 limited range, in Java scalare, sul platform thread**. Alloca un `byte[]` nuovo per ogni frame, e `fillImage` fa un `put` per pixel.
- Non c'è nessun tag colore. Il player assume BT.709 a queste risoluzioni, quindi **i colori virano leggermente**.
- Un thread di encoding con coda bloccante di 5 elementi: è l'unica pipeline vera del pacchetto.
- **Bug di correttezza:**
  - prima che il muxer parta (con audio + video), `drainEncoder` mette in coda dei `ByteBuffer` di output **dopo averli restituiti al codec** (`releaseOutputBuffer`), quindi i dati possono essere sovrascritti;
  - tutti gli elementi in coda condividono **la stessa istanza di `BufferInfo`**.
- `profileLevel` viene **ignorato**.
- `KEY_I_FRAME_INTERVAL = 1`.
- Le dimensioni non vengono allineate: con valori dispari va in `ArrayIndexOutOfBounds` (#8).
- `minSdk 19` ma usa `CompletableFuture` (API 24).

### 1.5 Percorso di un frame (upstream e OnSight sono uguali)

1. GPU: rasterizzazione.
2. Readback in un buffer Dart (`toByteData`).
3. Il codec del method channel copia il buffer nel messaggio.
4. Il messaggio diventa `NSData` o `byte[]` (copia).
5. Conversione (swizzle o YUV) con un'altra copia.
6. Encoder.

Per 1080×1920 sono **8,29 MB per frame, ~1,24 GB per 150 frame**, mossi 3-4 volte. Ogni passo aspetta il precedente (`await append`).

### 1.6 Gli encoder di OnSight a confronto

Rispetto all'upstream, gli encoder di OnSight hanno già:

- **iOS:** coda seriale (main libero), `.mp4` vero, `expectsMediaDataInRealTime = false`, pool di pixel buffer dell'adaptor, swizzle con vImage, `cancel`, attesa limitata nel tempo.
- **Android:** Surface di input con `lockHardwareCanvas`, quindi la conversione colore la fa il driver; fallback a dimensioni allineate a 16; thread dedicato.

Limiti rilevanti per il nuovo pacchetto:

- **Il PTS Android viene riscritto in uscita** contando i frame (`written * 1e6 / fps`). Questo:
  - impedisce le durate variabili (niente frame tenuti);
  - si rompe se l'encoder usa i B-frame (ordine di uscita diverso da quello di ingresso).
- Il fallback a 16 *scala* il frame (1350 diventa 1360): una leggera distorsione invece di un padding.
- Nessun tag colore, keyframe ogni secondo, nessun audio.
- Rimane il method channel con copie multiple.

### 1.7 Panorama dei pacchetti

| Pacchetto | Cosa fa | Percorso dati | Note |
|---|---|---|---|
| `video_frames` 1.3.1 (BSD-3, nov 2026, ~1k dl/mese) | decode ed encode RGBA verso H.264/HEVC, audio copiato | method channel | Il concorrente più vicino per l'encoding "frame verso mp4". Niente cattura di widget, niente timeline, niente CLI. |
| `fluvie_mobile_encoder` / `fluvie_web_encoder` (MIT) | render dei video "Fluvie" (stile Remotion) | encoder nativo; web con ffmpeg.wasm | Framework di composizione, non un encoder generico. |
| `flutter_story_encoder` (MIT) | encoder per "stories" | nativo | Adozione minima. |
| `widget_record_video` | registra un widget | FFmpeg + nativo | Fermo dal 2024. |
| `ffmpeg_streamer`, `miniav_recorder` | FFmpeg via FFI / registrazione A/V | FFI | Altro scopo. |

**Spazio libero:** nessuno combina queste cose:

- cattura offscreen dei widget deterministica;
- timeline con frame tenuti;
- consegna dei frame via FFI;
- stesso encoder usabile da una CLI Dart.

Sono questi i differenziatori da puntare. "Un altro encoder RGBA verso mp4" invece c'è già.

---

## 2. Alternativa 1: fork GitHub o repo nuova

| | Fork GitHub | Repo nuova con credito |
|---|---|---|
| Pro | Storia e genealogia visibili; i 15 fork e gli utenti dell'upstream lo trovano. | Storia pulita; niente banner "forked from" di un progetto archiviato; le PR non puntano all'upstream per default; la repo appare nelle ricerche di GitHub (i fork sono esclusi di default); può essere privata finché non è pronta. |
| Contro | Il codice ereditato verrebbe riscritto quasi tutto: il percorso FFI non riusa né l'ObjC né il Java. L'upstream è archiviato, quindi una PR verso di lui non avrebbe senso. | Si perde la genealogia automatica (si recupera con una riga nel README). |

**Raccomandazione: repo nuova.**

- Si parte dagli encoder di OnSight, che vanno riportati in C/ObjC: vedi §3.
- Si cita l'upstream nel README ("ispirato da / sostituto di flutter_quick_video_encoder, Unlicense").
- Licenza consigliata: **BSD-3-Clause** (coerente con l'ecosistema Dart) o MIT.
- **Da verificare prima:** il codice degli encoder è nato dentro OnSight. Va confermato che Dario può pubblicarlo come open source (proprietà del codice, eventuale società).

---

## 3. Alternativa 2: percorso dei frame verso il nativo (decide la struttura)

| Opzione | Copie per frame (dopo la readback) | Packaging iOS | CLI Dart può riusarlo? | Rischio |
|---|---|---|---|---|
| **A. Method channel** (upstream, OnSight, video_frames) | 2-3 (codec del messaggio, NSData/byte[], conversione) | Servono **sia SwiftPM sia podspec** | No | Basso, ma è il problema di oggi |
| **B. FFI classico in un plugin** (`ffiPlugin: true` + podspec/CMake) | 1 (copia + swizzle direttamente nel buffer del pool) | Servono ancora podspec e SwiftPM | Solo con build separate | Medio |
| **C. FFI + build hooks (code assets)** | 1 | **Nessun file di build iOS/Android**: il hook compila C/ObjC con `native_toolchain_c` | **Sì**: stesso pacchetto e stessa build su macOS | Medio: stack più giovane, da validare nella Fase 0 |

**Raccomandazione: C.** Dettagli:

- **Apple (iOS + macOS):**
  - Objective-C con API C esportata, compilato dal hook con i framework AVFoundation, CoreMedia, CoreVideo, VideoToolbox e Accelerate.
  - Ogni chiamata ObjC è avvolta in `@autoreleasepool`.
  - Lo Swift non si compila facilmente dal hook, quindi meglio ObjC. È lo stesso linguaggio dell'upstream, ma con il design di OnSight: coda seriale, adaptor con pool, vImage.
- **Android:**
  - C con NDK: `AMediaCodec` + `AMediaMuxer` (con un fd), input via `AMediaCodec_createInputSurface` (API 26) + **EGL/GLES**.
  - Il frame RGBA diventa una texture (`glTexSubImage2D`, oppure `AHardwareBuffer` + `EGLImage` per una copia in meno). Poi si disegna un quad e si chiama `eglPresentationTimeANDROID(pts)`.
  - Così il driver fa la conversione colore e il **PTS d'ingresso è vero**: frame tenuti possibili e B-frame sicuri.
  - Se ricordo bene, le docs Android dicono che la Surface di un encoder va disegnata con un'API hardware e che `lockCanvas` software non è supportato. È coerente con la scelta di OnSight di usare `lockHardwareCanvas` *(da verificare)*.
  - **`AMediaCodec_createInputSurface` è API 26, ma il `minSdk` di default di Flutter 3.50 (quello di OnSight) è 24.** **Decisione 2026-12-06 (Dario): il minimo su Android è API 26.** Le app che usano il pacchetto devono alzare `minSdk` a 26; sotto, `open` dà `unsupported`. Il percorso ByteBuffer con **libyuv** (BSD, SIMD) `ABGRToNV12` + tag BT.709 non serve più per API 24-25. Resta un'opzione futura come fallback per i driver EGL difettosi, se i test sui device lo richiedono; anche lì il PTS d'ingresso sarebbe esplicito.
  - Niente Java, niente JNI.
- **Consegna Dart → nativo:**
  - Chiamata FFI *leaf* con `Uint8List.address`.
  - Il nativo copia subito (con swizzle vImage su Apple) in uno slot di un **ring di N buffer** e mette il lavoro in coda al proprio thread, poi ritorna in ~1-2 ms (stima, da misurare).
  - Quando il nativo libera uno slot avvisa Dart con `NativeCallable.listener`. Questo dà la backpressure.
  - `append()` ritorna un `Future` che si completa quando c'è uno slot libero, non quando il frame è codificato.

**Cosa resta da verificare nella Fase 0 (spike di 1-2 giorni):**

- `native_toolchain_c` su iOS (device + simulatore) e su Android con ObjC e i framework.
- Firma e archiviazione con Xcode per l'App Store (l'XCFramework generato da Flutter).
- Nomi dei framework uguali su tutte le slice: è un vincolo noto delle docs Flutter.

**Fallback se lo spike fallisce:** opzione B, con lo stesso codice C/ObjC. Il design resta valido, cambia solo il packaging. In quel caso servono sia `Package.swift` sia podspec, perché le app dei consumatori possono usare l'uno o l'altro. Lo stato attuale del supporto SwiftPM/CocoaPods in Flutter 3.50 va verificato.

### 3.1 Zero-copy: cosa è possibile davvero

- In Flutter 3.50, `dart:ui` **non espone l'handle nativo** di un `ui.Image`: niente texture GL/Metal, niente IOSurface.
- `ImageByteFormat` dichiara esplicitamente che non sono previsti nuovi formati, quindi niente readback YUV.
- `Texture`/`SurfaceProducer` vanno nella direzione opposta (dal nativo verso Flutter).
- Lo zero-copy GPU vero richiederebbe un fork dell'engine, o `flutter_gpu` (sperimentale, solo Impeller, e senza export verso un encoder).

**L'obiettivo onesto è "1 readback GPU + 1 copia nativa"**, non zero-copy.

**Trucco possibile (sperimentale, Fase 3):** con un `FragmentShader` si può impacchettare il frame in **NV12 dentro un'immagine RGBA** (4 campioni Y per pixel, poi UV) prima della readback.

- Readback e copia scendono da 4 a 1,5 byte/pixel: **2,67× in meno** (3,1 MB invece di 8,3 MB a 1080×1920).
- La conversione BT.709 avviene in GPU.
- Il nativo passa i piani direttamente all'encoder.
- Si attiva solo se la Fase 0 mostra che la readback domina.

---

## 4. Struttura proposta (monorepo melos)

```
video_encoder_plus/                 # repo
├─ melos.yaml / pubspec.yaml (workspace)
├─ packages/
│  ├─ video_encoder_plus/           # Dart puro + FFI + build hook
│  │  ├─ hook/build.dart            # compila native/ per il target (C/ObjC)
│  │  ├─ native/
│  │  │  ├─ include/vep.h           # API C stabile (unico contratto)
│  │  │  ├─ apple/vep_apple.m       # AVAssetWriter, pool, vImage
│  │  │  └─ android/vep_android.c   # AMediaCodec + EGL (API 26+)
│  │  ├─ lib/
│  │  │  ├─ video_encoder_plus.dart
│  │  │  └─ src/
│  │  │     ├─ config.dart          # codec, profilo, bitrate, GOP, colore, container
│  │  │     ├─ timeline.dart        # segmenti, hold, durate, manifest
│  │  │     ├─ pipeline.dart        # coda limitata, backpressure, cancel, progress
│  │  │     ├─ backend.dart         # interfaccia EncoderBackend
│  │  │     ├─ backends/native_ffi.dart
│  │  │     ├─ backends/ffmpeg_process.dart   # desktop senza nativo, CLI
│  │  │     └─ sources/             # cartella PNG, pattern, stdin raw, manifest
│  │  ├─ bin/video_encoder_plus.dart  # CLI (Fase 4)
│  │  └─ test/                      # timeline, pipeline, manifest: puro Dart
│  └─ flutter_video_encoder_plus/   # Flutter, nessun codice nativo
│     └─ lib/src/
│        ├─ offscreen_renderer.dart # da OnSight: RenderView/PipelineOwner propri
│        ├─ widget_frame_source.dart# Widget Function(Duration t) → frame
│        ├─ precache.dart
│        └─ nv12_packer.dart        # Fase 3, shader opzionale
└─ example/ (app Flutter + script CLI), benchmark/
```

**Perché non 3-4 pacchetti subito:** un `video_encoder_plus_core` separato conterrebbe circa 500 righe di tipi, timeline e pipeline, e nessuno lo userebbe senza un backend. Va separato più tardi solo se arriva un secondo backend con dipendenze pesanti (per esempio web). La CLI vive in `bin/` (`dart pub global activate video_encoder_plus`) finché non ha dipendenze proprie.

### 4.1 Bozza di API (Dart 3.13+, primary constructors)

```dart
final encoder = await VideoEncoder.open(
  path: out,
  config: const EncoderConfig(
    width: 1080, height: 1920,
    codec: .h264, profile: .high,
    bitrate: 3_000_000, keyframeInterval: Duration(seconds: 2),
    color: .bt709, container: .mp4,
  ),
  timebase: const Timebase(30), // fps nominale; i PTS sono espliciti
);

await encoder.addFrame(rgba, at: Duration.zero);            // RGBA o NV12
await encoder.holdUntil(const Duration(seconds: 2));        // nessun frame nuovo
await encoder.addFrame(rgba2, at: const Duration(seconds: 2));
final file = await encoder.finish(end: const Duration(seconds: 5)); // tiene l'ultimo frame
// encoder.cancel() → cancella il file parziale
```

Lato Flutter:

```dart
final file = await WidgetVideo.render(
  size: const Size(360, 640), pixelRatio: 3,
  duration: const Duration(seconds: 5), fps: 30,
  wrap: wrapFrom(context),
  builder: (t) => GoalShareCard(frame: GoalShareTimeline(t)),
  isStatic: (from, to) => to <= introEnd ? false : true, // opzionale: hint per gli hold
  onProgress: ..., cancel: token,
);
```

---

## 5. Ottimizzazioni della composizione

Nella colonna "Guadagno" la parola *stima* indica numeri non misurati: vanno confermati nella Fase 0.

| # | Ottimizzazione | Come | Guadagno | Costo/rischio |
|---|---|---|---|---|
| 1 | **Pipeline render ∥ encode** | Non fare `await` sull'append prima di renderizzare il frame N+1. Coda limitata a 2-3 slot. Build e paint girano sull'isolate UI, la rasterizzazione e la readback sul raster thread, l'encoding sul thread nativo: sono già in parallelo, il codice di oggi le serializza. | stima: tempo totale ≈ stadio più lento invece della somma degli stadi | Basso. **Applicabile subito anche a OnSight**: è il guadagno più probabile per il video goal. |
| 2 | **FFI con 1 copia + backpressure** | §3 | elimina 1-2 copie da 8 MB/frame e il passaggio dal main thread | Medio (spike) |
| 3 | **Conversione colore in nativo/GPU** | Apple: vImage, poi BGRA all'encoder (VideoToolbox converte in hardware). Android: EGL (driver); libyuv solo se servirà un fallback per driver difettosi. Mai in Dart, mai scalare. | rispetto all'upstream, ordini di grandezza; rispetto a OnSight ~0 | Basso |
| 4 | **Frame statici: hold invece di duplicati** | Timeline con PTS espliciti. Il chiamante dichiara `isStatic`, oppure si confronta un hash veloce dell'RGBA (xxh3 su campioni) per scartare frame identici. Apple: PTS espliciti; `endSession(atSourceTime:)` da solo **non** basta *(verificato: vedi `phase1.md` §3)*. Android: PTS via EGL o ByteBuffer; per l'ultimo frame un duplicato finale al tempo di fine, perché MPEG4Writer usa il delta precedente come durata dell'ultimo campione *(verificato; lo stesso vale per AVAssetWriter: entrambi ridisegnano l'ultimo frame a metà dell'intervallo finale)*. | salta render + readback + encode dei tratti fermi. Utile per slideshow, sequenze con pause, manifest della CLI, e per file più piccoli (issue #5). **Nel video goal di OnSight il guadagno è circa 0**: `GoalShareTimeline` muove sempre i flecks (`flecksDrift = -t/400`) e la medaglia oscilla (`sway`) fino alla fine, quindi non ci sono tratti fermi. | **Richiede il PTS in ingresso**: incompatibile con la riscrittura in uscita di OnSight Android. Alcuni social re-encodano a CFR, ed è accettabile. |
| 5 | **Bitrate, profilo, GOP** | H.264 High, VBR. Keyframe ogni 2-4 s invece di 1 s (inutile per un file di 5 s condiviso). Su Apple `AVVideoMaxKeyFrameIntervalDurationKey`, `AVVideoExpectedSourceFrameRateKey`, `AllowFrameReordering` (B-frame). Su Android `KEY_PROFILE`/`KEY_LEVEL` e `BITRATE_MODE_VBR`. Opzione **HEVC** (file più piccolo) e **HEVC with alpha** su Apple per sticker trasparenti. | qualità/MB migliore, stima −15/−30% di peso a parità di qualità | Basso. HEVC: compatibilità di upload da verificare. |
| 6 | **Tag colore BT.709** | Apple: `AVVideoColorPropertiesKey` (709/709/709). Android: `KEY_COLOR_STANDARD/RANGE/TRANSFER` (API 24). | niente viraggio di colore tra un player e l'altro | Basso, correttezza |
| 7 | **Dimensioni** | Pari obbligatorie. Su Android, se serve, si allinea a 16 con **padding** (riempimento sul bordo), non con la scala. Errore chiaro per valori dispari (#8). | niente crash né distorsione | Basso |
| 8 | **Readback ridotta (NV12 nello shader)** | §3.1 | stima −62% di byte di readback e copia | Alto, sperimentale; solo se la Fase 0 lo giustifica |
| 9 | **Audio opzionale** | (a) mux di un file audio esistente in passthrough (come `video_frames`), (b) PCM in AAC con timestamp **dal numero di campioni**, non dagli fps. Interleaving corretto (il bug dell'upstream qui sparisce). | musica e suoni nei video condivisi | Medio. Prima (a), poi (b). |
| 10 | **Render dell'albero** | Riusare l'`OffscreenRenderer` di OnSight (build mirato, niente vsync). `toImageSync` sul layer evita un passaggio asincrono. Precache delle immagini obbligatoria (già fatto). | piccolo | Basso |

Il **render dei frame in parallelo** con più isolate non è praticabile per i widget: l'albero vive nell'isolate UI e la rasterizzazione è una sola. La parallelizzazione reale è quella del punto 1 (stadi diversi su thread diversi). Per le sorgenti non Flutter, come i PNG della CLI, invece sì: si decodificano N immagini in parallelo con `Isolate.run`.

---

## 6. CLI: backend e input

### 6.1 Input

| Input | Forma | Note |
|---|---|---|
| Cartella | `--input frames/` (ordine naturale per nome) | PNG/JPEG/WebP decodificati in isolate paralleli |
| Pattern | `--input 'out/frame_%04d.png'` o glob | stesso formato di ffmpeg |
| stdin | `--raw rgba --size 1080x1920 --fps 30 -` | per pipe da altri tool, zero file intermedi |
| **Manifest** | JSON/YAML: `[{file, duration}]` o `{frames, holds}` | **è il formato della timeline del pacchetto**, lo stesso usato da Flutter. È il vero valore aggiunto rispetto a ffmpeg. |

### 6.2 Backend

| Backend | Pro | Contro |
|---|---|---|
| **ffmpeg di sistema** (processo, stdin `rawvideo`) | Tutti i formati e tutte le piattaforme, zero build, nessun problema di licenza (non lo linkiamo) | Dipendenza esterna. **Da solo è un wrapper di un comando ffmpeg di una riga**: poco valore. |
| **Nativo via hooks** (lo stesso del plugin) | macOS senza ffmpeg, encoder hardware, stessa identica qualità del mobile | Solo su macOS all'inizio |
| Windows Media Foundation (C++) | Encoder H.264 di sistema, brevetti coperti dall'OS | Altra piattaforma da mantenere: più avanti |
| Linux | Nessun encoder di sistema. Bundling di x264 = GPL; OpenH264 copre i brevetti solo se il binario si scarica da Cisco; VA-API dipende dall'hardware. | **Su Linux si resta su ffmpeg di sistema**, oppure AV1/VP9 royalty-free (rav1e/libvpx) in WebM come opzione futura |
| Pure Dart | Fattibile solo per GIF/APNG (`package:image`) | Non esiste un encoder H.264 in Dart: niente MP4 |

**Raccomandazione per la CLI:**

- Rimandarla alla **Fase 4**.
- Primo backend: nativo su macOS, con ffmpeg di sistema come fallback su Windows e Linux.
- Si giustifica con tre cose: (1) manifest e timeline condivisi con Flutter, (2) niente ffmpeg su macOS, (3) è l'harness di test e benchmark dell'encoder senza un'app Flutter, che serve comunque.
- Non va presentata come "alternativa a ffmpeg".

### 6.3 Web (più avanti)

**WebCodecs** `VideoEncoder` + muxer MP4 in JS via `dart:js_interop`, con `VideoFrame` da un `ImageBitmap`. Encoder hardware nel browser, niente ffmpeg.wasm. Supporto: Chromium, Safari 17+, Firefox 130+ *(versioni da verificare)*. Diventa un backend dello stesso `EncoderBackend`.

---

## 7. Roadmap a fasi

| Fase | Contenuto | Uscita / criterio |
|---|---|---|
| **0. Misura + spike** (2-3 gg) | (a) Benchmark per stadio sull'export di OnSight attuale: build/layout/paint, `toImage`, `toByteData`, append sul channel, conversione nativa, attesa dell'encoder. Su un iPhone reale e un Android di fascia media, 1080×1920 e 1080×1350. (b) Spike dei build hooks: un `.m` e un `.c` banali compilati e chiamati via FFI su iOS (device + archive) e Android. | Tabella dei tempi; decisione "opzione C oppure B". Obiettivo indicativo da fissare dopo la misura (per esempio export di 5 s in meno di X s sul device di riferimento). |
| **1. Encoder Apple + Android via FFI** | API §4.1, ring buffer + backpressure, Android EGL (API 26+, minimo deciso il 2026-12-06), PTS espliciti, hold, cancel, tag BT.709, GOP/profilo/bitrate, errori tipizzati. Test puri della timeline. | Parità con OnSight; i benchmark della Fase 0 migliorano. OnSight migra (sostituisce `GoalVideoChannel`). |
| **2. Pacchetto Flutter** | `OffscreenRenderer` + `WidgetVideo.render` con pipeline render ∥ encode, hint `isStatic` e dedup per hash, precache. Esempio. | Video di OnSight generato dal pacchetto; il tempo si avvicina al tempo dello stadio più lento. |
| **3. Extra di qualità** | HEVC (+alpha su Apple), audio (passthrough, poi PCM→AAC), NV12 nello shader se la Fase 0 lo giustifica. | Opzioni documentate, test su device. |
| **4. CLI + desktop** | `bin/`: cartella/pattern/stdin/manifest; backend nativo macOS e ffmpeg di sistema. Più avanti Windows MF, Linux AV1/VP9. | `dart pub global activate`; esempio con manifest. |
| **5. Pubblicazione** | README, CHANGELOG, docs, CI manuale (come le altre repo di Dario), pub.dev. | **Solo dopo l'ok di Dario e la conferma di account/organizzazione.** |

---

## 8. Rischi

| Rischio | Impatto | Mitigazione |
|---|---|---|
| I build hooks sono giovani su iOS (archive, firma, nomi dei framework, simulatore) | Blocca l'opzione C | Spike in Fase 0; fallback all'opzione B con lo stesso codice C/ObjC |
| La readback GPU domina e l'FFI rende poco | Si investe sulla cosa sbagliata | Fase 0 *prima* di tutto; ottimizzazione 1 (pipeline) e 4 (hold) indipendenti dal trasporto |
| Varietà dei driver Android (EGL, dimensioni non multiple di 16, B-frame, colore) | Video corrotti su alcuni device | Eventuale fallback ByteBuffer + libyuv, padding a 16, test su 3-4 SoC (Qualcomm, Exynos, MediaTek, Tensor) |
| Durate variabili e re-encode dei social | Gli hold diventano frame duplicati dopo l'upload | Accettabile: il risparmio sta nel tempo di export, non nel file finale. Opzione `constantFrameRate: true` |
| Proprietà del codice degli encoder di OnSight | Non si può pubblicare | Confermare con Dario prima di copiare codice |
| Brevetti/licenze dei codec su desktop | Problemi legali | Solo encoder di sistema o ffmpeg esterno; niente x264 incluso |
| Concorrenza (`video_frames`) | Scarsa adozione | Puntare sui differenziatori: widget, timeline, hold, FFI, CLI |
| Manutenzione (l'upstream è morto proprio per questo) | Abbandono | Superficie piccola: 2 pacchetti, 2 piattaforme native al lancio, desktop e web dopo |

---

## 9. Decisioni (2026-12-06)

1. **Repo nuova** con credito all'upstream, non un fork GitHub: `dariowskii/flutter_video_encoder_plus`, account personale (non l'organizzazione OnSight).
2. Licenza **MIT**.
3. Ancora aperto: via libera alla Fase 0 (misure + spike dei build hooks).
4. Ancora aperto: conferma che il codice degli encoder di OnSight può diventare open source. Finché non arriva, nessun codice di OnSight entra nella repo.
