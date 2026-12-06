// FFI bindings of `native/include/vep.h`. The library is built by
// `hook/build.dart` as the code asset of this file.
// FFI structs cannot have constructors, primary or not.
// ignore_for_file: public_member_api_docs, non_constant_identifier_names
// ignore_for_file: use_primary_constructors

import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// C ABI version these bindings match.
const vepAbiVersion = 2;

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
}

final class VepEncoder extends Opaque;

typedef VepCallback = Void Function(Int64, Int32, Int32, Int64);

@Native<Int32 Function()>(isLeaf: true)
external int vep_abi_version();

@Native<Pointer<Utf8> Function()>(isLeaf: true)
external Pointer<Utf8> vep_backend();

@Native<Int32 Function(Int32, Int32)>()
external int vep_h264_probe(int width, int height);

@Native<
  Pointer<VepEncoder> Function(
    Pointer<Utf8>,
    Pointer<VepConfig>,
    Int64,
    Pointer<NativeFunction<VepCallback>>,
    Pointer<Int32>,
  )
>()
external Pointer<VepEncoder> vep_encoder_open(
  Pointer<Utf8> path,
  Pointer<VepConfig> config,
  int user,
  Pointer<NativeFunction<VepCallback>> callback,
  Pointer<Int32> outCode,
);

@Native<Int32 Function(Pointer<VepEncoder>, Pointer<Uint8>, Int64)>(
  isLeaf: true,
)
external int vep_encoder_append(
  Pointer<VepEncoder> encoder,
  Pointer<Uint8> rgba,
  int pts,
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
