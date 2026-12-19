/// Windows Data Protection API: encrypts data so only the current Windows
/// user (on this PC) can decrypt it. Profiles carry private keys and the
/// secret store carries passwords, so both are kept this way on disk.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

/// Encrypts / decrypts the at-rest files. Tests use [PlainCodec].
abstract class SecretCodec {
  Uint8List protect(Uint8List data);
  Uint8List unprotect(Uint8List data);
}

class PlainCodec implements SecretCodec {
  const PlainCodec();
  @override
  Uint8List protect(Uint8List data) => data;
  @override
  Uint8List unprotect(Uint8List data) => data;
}

class DpapiCodec implements SecretCodec {
  const DpapiCodec();

  static const _cryptprotectUiForbidden = 0x1;

  // Ties the blobs to Burrow, so another app calling DPAPI for the same
  // user can't decrypt them by accident.
  static final _entropy = Uint8List.fromList(
    'Burrow profile store v1'.codeUnits,
  );

  @override
  Uint8List protect(Uint8List data) => _run(data, encrypt: true);

  @override
  Uint8List unprotect(Uint8List data) => _run(data, encrypt: false);

  Uint8List _run(Uint8List data, {required bool encrypt}) {
    if (!Platform.isWindows) {
      throw UnsupportedError('DPAPI is only available on Windows');
    }
    final input = calloc<CRYPT_INTEGER_BLOB>();
    final entropy = calloc<CRYPT_INTEGER_BLOB>();
    final output = calloc<CRYPT_INTEGER_BLOB>();
    final inBuf = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    final entBuf = calloc<Uint8>(_entropy.length);
    try {
      inBuf.asTypedList(data.length).setAll(0, data);
      entBuf.asTypedList(_entropy.length).setAll(0, _entropy);
      input.ref
        ..cbData = data.length
        ..pbData = inBuf;
      entropy.ref
        ..cbData = _entropy.length
        ..pbData = entBuf;
      final ok = encrypt
          ? CryptProtectData(
              input,
              nullptr,
              entropy,
              nullptr,
              nullptr,
              _cryptprotectUiForbidden,
              output,
            )
          : CryptUnprotectData(
              input,
              nullptr,
              entropy,
              nullptr,
              nullptr,
              _cryptprotectUiForbidden,
              output,
            );
      if (ok == 0) {
        throw OSError('CryptProtectData failed', GetLastError());
      }
      final result = Uint8List.fromList(
        output.ref.pbData.asTypedList(output.ref.cbData),
      );
      LocalFree(output.ref.pbData);
      return result;
    } finally {
      // Don't leave plaintext in freed native memory.
      inBuf.asTypedList(data.length).fillRange(0, data.length, 0);
      calloc
        ..free(input)
        ..free(entropy)
        ..free(output)
        ..free(inBuf)
        ..free(entBuf);
    }
  }
}
