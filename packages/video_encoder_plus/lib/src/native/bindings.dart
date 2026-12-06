// FFI bindings of `native/include/vep.h`. The library is built by
// `hook/build.dart` as the code asset of this file.
// ignore_for_file: public_member_api_docs, non_constant_identifier_names

import 'dart:ffi';

import 'package:ffi/ffi.dart';

@Native<Int32 Function()>(isLeaf: true)
external int vep_abi_version();

@Native<Pointer<Utf8> Function()>(isLeaf: true)
external Pointer<Utf8> vep_backend();

@Native<Int32 Function(Int32, Int32)>()
external int vep_h264_probe(int width, int height);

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
