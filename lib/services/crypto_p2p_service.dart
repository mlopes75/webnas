import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

class CryptoP2pService {
  final SecretKey _aesKey;
  static final Random _rng = Random.secure();
  static final AesGcm _cipher = AesGcm.with256bits();

  CryptoP2pService._(this._aesKey);

  static String gerarChaveSessao() {
    final bytes = Uint8List.fromList(List.generate(16, (_) => _rng.nextInt(256)));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static Future<CryptoP2pService> fromCredentials({
    required String sessionKey,
    required String pin,
    required String roomId,
  }) async {
    final segredoCombinado = '$sessionKey:${pin.trim()}';
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: 120000,
      bits: 256,
    );

    final aesKey = await pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(segredoCombinado)),
      nonce: utf8.encode('webnas-2fa-salt:$roomId'),
    );

    return CryptoP2pService._(aesKey);
  }

  Future<String> cifrarTexto(String texto) async {
    final cifrado = await cifrarBytes(Uint8List.fromList(utf8.encode(texto)));
    return base64Encode(cifrado);
  }

  Future<String> decifrarTexto(String payloadBase64) async {
    final decifrado = await decifrarBytes(base64Decode(payloadBase64));
    return utf8.decode(decifrado);
  }

  Future<Uint8List> cifrarBytes(Uint8List dados) async {
    final iv = Uint8List.fromList(List.generate(12, (_) => _rng.nextInt(256)));
    final secretBox = await _cipher.encrypt(
      dados,
      secretKey: _aesKey,
      nonce: iv,
    );

    final cipherText = secretBox.cipherText;
    final macBytes = secretBox.mac.bytes;
    final resultado = Uint8List(12 + cipherText.length + macBytes.length);
    resultado.setRange(0, 12, iv);
    resultado.setRange(12, 12 + cipherText.length, cipherText);
    resultado.setRange(12 + cipherText.length, resultado.length, macBytes);
    return resultado;
  }

  Future<Uint8List> decifrarBytes(Uint8List pacote) async {
    if (pacote.length < 28) {
      throw Exception('Pacote cifrado inválido');
    }
    final iv = pacote.sublist(0, 12);
    final macStart = pacote.length - 16;
    final cipherText = pacote.sublist(12, macStart);
    final macBytes = pacote.sublist(macStart);

    final secretBox = SecretBox(
      cipherText,
      nonce: iv,
      mac: Mac(macBytes),
    );

    final plain = await _cipher.decrypt(
      secretBox,
      secretKey: _aesKey,
    );
    return Uint8List.fromList(plain);
  }
}
