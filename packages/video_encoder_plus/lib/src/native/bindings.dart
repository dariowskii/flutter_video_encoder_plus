// FFI bindings of `native/include/vep.h`. The library is built by
// `hook/build.dart` as the code asset of this file.
// FFI structs cannot have constructors, primary or not.
// ignore_for_file: public_member_api_docs, non_constant_identifier_names
// ignore_for_file: use_primary_constructors

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// C ABI version these bindings match.
const vepAbiVersion = 4;

// Flags (tests only).
const vepFlagForceAlign = 1;

// Result codes.
const vepOk = 0;
const vepErrorArgument = 1;
const vepErrorUnsupported = 2;
const vepErrorBusy = 3;
const vepErrorState = 4;
const vepErrorIo = 5;
const vepErrorEncoder = 6;

// Events.
const vepEventSlotFree = 1;
const vepEventFinished = 2;
const vepEventCancelled = 3;
const vepEventFailed = 4;

final class VepConfig extends Struct {
  @Int32()
  external int width;
  @Int32()
  external int height;
  @Int32()
  external int codec;
  @Int32()
  external int profile;
  @Int32()
  external int color;
  @Int32()
  external int container;
  @Int64()
  external int bitrate;
  @Int32()
  external int keyframe_interval_ms;
  @Int32()
  external int frame_rate;
  @Int32()
  external int timescale;
  @Int32()
  external int slots;
  @Int32()
  external int alpha;
  @Int32()
  external int flags;
  @Int32()
  external int test_fail_frame;
  @Int32()
  external int audio_sample_rate;
  @Int32()
  external int audio_channels;
  @Int64()
  external int audio_bitrate;
}

final class VepEncoder extends Opaque;

typedef VepCallback = Void Function(Int64, Int32, Int32, Int64);

@Native<Int32 Function()>(isLeaf: true)
external int vep_abi_version();

@Native<Int32 Function()>(isLeaf: true)
external int vep_config_size();

@Native<Pointer<Utf8> Function()>(isLeaf: true)
external Pointer<Utf8> vep_backend();

@Native<Int32 Function(Int32, Int32)>()
external int vep_h264_probe(int width, int height);

@Native<
  Pointer<VepEncoder> Function(
    Pointer<Utf8>,
    Pointer<VepConfig>,
    Pointer<Utf8>,
    Int64,
    Pointer<NativeFunction<VepCallback>>,
    Pointer<Int32>,
    Pointer<Utf8>,
    Int32,
  )
>()
external Pointer<VepEncoder> vep_encoder_open(
  Pointer<Utf8> path,
  Pointer<VepConfig> config,
  Pointer<Utf8> audioPath,
  int user,
  Pointer<NativeFunction<VepCallback>> callback,
  Pointer<Int32> outCode,
  Pointer<Utf8> outError,
  int errorCapacity,
);

@Native<Int32 Function(Pointer<VepEncoder>, Pointer<Uint8>, Int64)>(
  isLeaf: true,
)
external int vep_encoder_append(
  Pointer<VepEncoder> encoder,
  Pointer<Uint8> rgba,
  int pts,
);

@Native<Void Function(Pointer<VepEncoder>, Pointer<Int32>, Pointer<Int32>)>(
  isLeaf: true,
)
external void vep_encoder_output_size(
  Pointer<VepEncoder> encoder,
  Pointer<Int32> width,
  Pointer<Int32> height,
);

@Native<Int32 Function(Pointer<VepEncoder>, Pointer<Int16>, Int32)>(
  isLeaf: true,
)
external int vep_encoder_append_audio(
  Pointer<VepEncoder> encoder,
  Pointer<Int16> pcm,
  int frames,
);

@Native<Int32 Function(Pointer<VepEncoder>)>(isLeaf: true)
external int vep_encoder_free_slots(Pointer<VepEncoder> encoder);

@Native<Int32 Function(Pointer<VepEncoder>, Int64)>(isLeaf: true)
external int vep_encoder_finish(Pointer<VepEncoder> encoder, int endPts);

@Native<Void Function(Pointer<VepEncoder>)>(isLeaf: true)
external void vep_encoder_cancel(Pointer<VepEncoder> encoder);

/// Takes `Pointer<Void>` so its address can back a `NativeFinalizer`.
@Native<Void Function(Pointer<Void>)>(isLeaf: true)
external void vep_encoder_destroy(Pointer<Void> encoder);

@Native<Pointer<Utf8> Function(Pointer<VepEncoder>)>(isLeaf: true)
external Pointer<Utf8> vep_encoder_error(Pointer<VepEncoder> encoder);

@Native<
  Pointer<Uint8> Function(
    Pointer<Utf8>,
    Int32,
    Int32,
    Pointer<Int32>,
    Pointer<Int32>,
    Pointer<Int32>,
  )
>()
external Pointer<Uint8> vep_image_load(
  Pointer<Utf8> path,
  int width,
  int height,
  Pointer<Int32> outWidth,
  Pointer<Int32> outHeight,
  Pointer<Int32> outCode,
);

@Native<Pointer<Uint8> Function(Int64)>(isLeaf: true)
external Pointer<Uint8> vep_buffer_alloc(int size);

@Native<Void Function(Pointer<Uint8>)>(isLeaf: true)
external void vep_buffer_free(Pointer<Uint8> buffer);

@Native<Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Int32, Int32, Int32)>(
  isLeaf: true,
)
external int vep_rgba_to_bgra(
  Pointer<Uint8> src,
  Pointer<Uint8> dst,
  int width,
  int height,
  int dstStride,
);

@Native<Void Function(Pointer<Uint8>, Pointer<Uint8>, Int64)>(isLeaf: true)
external void vep_copy(Pointer<Uint8> src, Pointer<Uint8> dst, int size);

// Calls that pass a Dart list's `.address` stay in this library. The FFI
// transform adds a variant of the binding for such calls to the library
// that declares it, and an incremental compiler (dart test) can reuse
// this library compiled without the variant when the call is elsewhere.

/// [vep_rgba_to_bgra] reading straight from [src].
int vepRgbaToBgraFrom(
  Uint8List src,
  Pointer<Uint8> dst,
  int width,
  int height,
  int dstStride,
) => vep_rgba_to_bgra(src.address, dst, width, height, dstStride);

/// [vep_copy] reading straight from [src].
void vepCopyFrom(Uint8List src, Pointer<Uint8> dst, int size) =>
    vep_copy(src.address, dst, size);
