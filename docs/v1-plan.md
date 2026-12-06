# Piano della v1 (pub.dev)

Data: 2026-12-06. Decisione di Dario: la prima versione pubblicata contiene tutto. Fase 2 (pacchetto Flutter), padding a 16 su Android, audio, HEVC con alpha, CLI + desktop. Solo dopo OnSight passa alla dipendenza da pub.dev. Il branch `feature/video-encoder-plus` di onsight-app resta fermo fino ad allora.

## Controlli preliminari (fatti)

| Controllo | Esito |
|---|---|
| Nomi su pub.dev | `video_encoder_plus` e `flutter_video_encoder_plus` liberi (404 sull'API) |
| `dart pub publish --dry-run` di `video_encoder_plus` | OK: l'archivio contiene `hook/` e `native/` (22 KB) |
| `dart run` / `dart build cli` con il build hook | OK: `dart build cli` produce `bundle/bin` + `bundle/lib/libvideo_encoder_plus.dylib` |
| `dart pub global run` (sorgente path) | **Non esegue il build hook**: la libreria non si trova. La CLI si distribuisce con `dart run video_encoder_plus` (dipendenza del progetto) e `dart build cli`. Da ricontrollare dopo la pubblicazione con `global activate` da pub.dev. |
| `flutter test` su macOS carica la libreria nativa | OK: i test widget → MP4 girano sull'host con ffprobe |

## Superficie v1 da fissare una volta sola

### ABI C v3

L'ABI sale una volta sola, per tutti i cambi.

- `vep_config` aggiunge:
  - `flags`: `VEP_FLAG_FORCE_ALIGN` serve solo ai test, per forzare il percorso del padding;
  - `alpha`: 0 o 1.
- `vep_config_size()` restituisce `sizeof(vep_config)`. Dart lo confronta con `sizeOf<VepConfig>()` al caricamento: un campo fuori posto nella struct scritta a mano non lo cattura la versione.
- `vep_encoder_output_size(enc, &w, &h)` dà le dimensioni reali del file, che dopo il padding possono essere più grandi di quelle chieste.
- Audio:
  - `vep_audio_config` per l'AAC: sample rate, canali, bitrate;
  - `vep_encoder_append_audio(enc, pcm_s16_interleaved, frames)`;
  - `audio_path` in `open` per copiare la traccia di un file così com'è (passthrough).

### Dart

- `VideoEncoder.open` diventa **async** (`Future<VideoEncoder>`), perché il backend ffmpeg apre un processo. Sceglie il backend: nativo dove c'è, ffmpeg di sistema su Windows/Linux (o se chiesto).
- `VideoEncoder.outputSize`.
- Audio:
  - `EncoderConfig.audio: AudioConfig?` per PCM verso AAC; `addAudio(Int16List samples)` riceve PCM interleaved e il tempo si conta dai campioni;
  - `audioFile: String?` per il passthrough.
- **Durate:** comanda il video. L'audio oltre la fine del video si taglia; un audio più corto lascia silenzio.
- **Alpha:** solo HEVC su Apple, in `.mov`.
  - L'input è RGBA **premoltiplicato**, cioè quello che dà `toByteData(format: .rawRgba)` in Flutter. Il pixel buffer si tagga premoltiplicato.
  - Su Android, e con H.264, `alpha: true` dà `unsupported`.
  - Si verifica rileggendo l'alpha di un pixel con AVFoundation, non dal `pix_fmt`.

### Flutter (`flutter_video_encoder_plus`)

- `OffscreenRenderer`: spostato da `example/` a `lib/src/`; Dario ha dato l'OK al codice.
- `WidgetVideo.render(...)`:
  - parametri: `size`, `pixelRatio`, `duration`, `fps`, `builder: (Duration t) → Widget`, `wrap`, `config`;
  - `isStatic: (Duration t) → bool`: il frame a `t` è uguale al precedente, quindi non si disegna e diventa un hold;
  - `onProgress`, cancellazione;
  - audio opzionale.
- Il parallelo render ∥ encode c'è già: `addFrame` copia e ritorna. La dedup per hash dopo la readback farebbe risparmiare solo la copia (~0,3 ms), quindi non si fa senza una misura che la giustifichi.

### CLI (`bin/video_encoder_plus.dart`)

- Input:
  - manifest JSON con `[{file, duration}]`, la stessa timeline dell'API;
  - cartella o pattern di immagini;
  - stdin raw RGBA con `--size` e `--fps`.
- Decodifica delle immagini:
  - su macOS con ImageIO nella libreria nativa (`vep_image_load`), senza dipendenze Dart pesanti;
  - con il backend ffmpeg, ffmpeg legge i file da solo (concat demuxer con le durate).
- Desktop:
  - macOS: backend nativo;
  - Windows/Linux: ffmpeg di sistema;
  - Windows Media Foundation non entra nella v1: non si può compilare né testare da questo Mac.

## Audio su Android (fatto)

Provato sull'emulatore con la smoke (`smoke_audio_*.mp4`, controllati con ffprobe e `volumedetect`):

| Caso | Esito |
|---|---|
| PCM → AAC in due blocchi attorno al video | audio 2,02 s, video 2,00 s, decodifica pulita, -11,9 dB |
| 5 s di audio sotto 2 s di video | tagliato: 2,02 s |
| 0,5 s di silenzio mono | traccia di 0,56 s, video 2,00 s |
| Traccia configurata ma mai riempita | silenzio lungo quanto il video |
| 2 s di video 1080x1920, poi l'audio dopo l'ultimo frame | audio 2,02 s, -11,9 dB; nessun campione video in coda |
| File AAC (copiato) | 2,02 s, -11,9 dB |
| WAV mono (decodificato e codificato in AAC) | 2,02 s, -11,9 dB |
| File mancante / file senza audio | `io` / `argument` |

- L'audio si scrive solo fino al video già scritto, così la fine del video può tagliarlo. I pacchetti AAC che iniziano dalla fine in poi si scartano.
- Il muxer parte quando entrambe le tracce hanno il formato; prima, i campioni si copiano in coda. Il formato AAC-LC (con il suo `csd-0`) si costruisce all'apertura e si confronta con quello dell'encoder quando arriva: così il video non aspetta l'audio in memoria. In coda resta solo l'audio, finché arriva il formato del video.
- File: AAC copiato così com'è; gli altri formati decodificati con MediaCodec (16 bit, 1-2 canali) e codificati in AAC 128k.
- **Limite noto:** l'encoder AAC di Android aggiunge 2048 campioni di priming e MPEG4Writer non scrive l'edit list. L'audio codificato da PCM parte quindi in ritardo sul video: misurato 2050 campioni (46,5 ms) all'inizio della sinusoide, decodificando `smoke_audio_pcm.mp4`. Su Apple AVAssetWriter compensa. La copia di un file AAC esterno (con il priming nell'edit list) non è provata: il file copiato nella smoke viene da questo encoder e ha lo stesso ritardo.
- Traccia PCM configurata e mai riempita: silenzio lungo quanto il video su entrambi i backend (su Apple AVAssetWriter altrimenti la omette; test `audio_test.dart`).

## CLI e backend ffmpeg (fatto)

- **Backend ffmpeg:**
  - I frame vanno nello stdin di ffmpeg come stream Matroska (RGBA raw, `V_UNCOMPRESSED`), ognuno con il suo tempo.
  - L'ultimo frame porta la sua durata (`BlockDuration`), quindi la fine è esatta senza ripetere il frame.
  - Il PCM è una seconda traccia dello stesso stream, scritta solo fino al video già scritto.
  - Un file audio si decodifica a PCM con un secondo ffmpeg, letto a richiesta.
  - I tag colore si mettono con il filtro `setparams`: ffmpeg 9 ignora `-colorspace` e simili per questi encoder.
- **Controlli:**
  - ffmpeg mancante, più vecchio di 5.1 o senza `libx264`/`libx265`/`aac` dà `unsupported`;
  - alpha dà `unsupported`;
  - `cancel` uccide il processo e cancella il file.
- **Build hook:** compila solo per Apple e Android, quindi Windows e Linux non hanno bisogno di un compilatore C. `vep_generic.c` è stato tolto.
- **Prove fatte prima di scrivere il backend** (ffmpeg 9.0.2):
  - audio dopo 600 frame 1080x1920, e traccia mai riempita: entrambi OK;
  - ffmpeg occupa ~800 MB a 1080x1920, indipendentemente dall'audio;
  - `-probesize` piccolo rompe l'input, quindi si usano i valori di default.
- **Test:** `encoder_test` e `audio_test` girano ogni caso su entrambi i backend su macOS.
- **Immagini per la CLI:**
  - `vep_image_load` (ImageIO, orientamento EXIF, ridimensionamento "cover") su Apple;
  - ffmpeg (PAM, premoltiplicato in Dart) altrove;
  - `image_loader_test` confronta le due strade.
- **CLI** (`bin/video_encoder_plus.dart`, logica in `lib/src/cli.dart`):
  - input: `--manifest`, `--images` (cartella o pattern) e `--raw` da stdin;
  - Ctrl-C esce con 130 e cancella il file;
  - `dart run video_encoder_plus` e `dart build cli` provati;
  - `cli_test` gira su entrambi i backend.
- **Non provato:** Windows e Linux reali.

## Ordine di lavoro

1. ABI v3 + `open` async + padding Android (fallback se `configure` rifiuta; forzabile nei test).
2. Pacchetto Flutter + test widget → MP4 sull'host.
3. Audio: passthrough, poi PCM verso AAC. Su Android il muxer parte solo dopo che tutte le tracce sono aggiunte, e il formato del video arriva tardi: i campioni si tengono in coda fino ad allora.
4. HEVC con alpha (Apple).
5. CLI + backend ffmpeg.
6. Pubblicazione:
   - README, CHANGELOG ed esempi;
   - versione 0.x: Android è provato solo sull'emulatore;
   - dry-run, poi il publish lo lancia Dario o lo approva esplicitamente;
   - infine OnSight passa alla versione hosted.

Ogni fase deve compilare anche con la toolchain di OnSight (Flutter 3.47.8 / Dart 3.13.7). I vincoli `environment` saranno quelli effettivamente provati.
