import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'base_datos.dart';

/// Cliente del API REST de DogTrips (Django + PostgreSQL en Neon).
///
/// Es la unica clase que habla HTTP, igual que BaseDatos es la unica que habla
/// con SQLite. No sabe nada de pantallas ni de SQLite: manda JSON, recibe JSON.
///
/// Errores: todo se convierte en [ErrorDeDatos] con un mensaje para el
/// usuario, asi las pantallas lo atrapan igual que un error de SQLite.
class Api {
  Api._();
  static final Api instancia = Api._();

  /// Direccion del servidor. 10.0.2.2 es, desde el emulador de Android, la
  /// laptop que lo corre. Se puede cambiar sin tocar codigo:
  ///   flutter run --dart-define=API_URL=http://192.168.1.50:8000
  static const urlBase = String.fromEnvironment(
    'API_URL',
    defaultValue: 'http://10.0.2.2:8000',
  );

  /// Si el servidor no contesta en este tiempo, se da por caido. Sin limite,
  /// la pantalla se quedaria cargando para siempre.
  static const _espera = Duration(seconds: 12);

  /// Token del dueno. Lo pone [Sincronizador] al leerlo de SQLite.
  String? token;

  Map<String, String> get _encabezados => {
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    if (token != null) 'Authorization': 'Token $token',
  };

  Uri _url(String ruta) => Uri.parse('$urlBase/api/$ruta');

  Future<dynamic> get(String ruta) =>
      _enviar(() => http.get(_url(ruta), headers: _encabezados));

  Future<dynamic> post(String ruta, [Object? cuerpo]) => _enviar(
    () => http.post(
      _url(ruta),
      headers: _encabezados,
      body: cuerpo == null ? null : jsonEncode(cuerpo),
    ),
  );

  Future<dynamic> put(String ruta, Object cuerpo) => _enviar(
    () => http.put(_url(ruta), headers: _encabezados, body: jsonEncode(cuerpo)),
  );

  Future<dynamic> patch(String ruta, Object cuerpo) => _enviar(
    () =>
        http.patch(_url(ruta), headers: _encabezados, body: jsonEncode(cuerpo)),
  );

  Future<dynamic> delete(String ruta) =>
      _enviar(() => http.delete(_url(ruta), headers: _encabezados));

  /// Hace la peticion y traduce la respuesta.
  ///
  /// 2xx -> el JSON ya decodificado (Map o List), o null si viene vacio.
  /// 4xx -> el servidor explica que estuvo mal en {"detalle": "..."}; ese
  ///        texto es el que ve el usuario (ej. "Ese horario ya esta ocupado").
  /// Sin red / sin respuesta -> mensaje de conexion.
  Future<dynamic> _enviar(Future<http.Response> Function() peticion) async {
    final http.Response r;
    try {
      r = await peticion().timeout(_espera);
    } on TimeoutException catch (e) {
      throw ErrorDeApi('El servidor tardó demasiado en responder.', 0, e);
    } on http.ClientException catch (e) {
      throw ErrorDeApi('No hay conexión con el servidor de DogTrips.', 0, e);
    }

    // utf8.decode y no r.body: asi los acentos y la ñ llegan bien aunque el
    // servidor no declare el juego de caracteres.
    final texto = utf8.decode(r.bodyBytes);
    final datos = texto.isEmpty ? null : jsonDecode(texto);

    if (r.statusCode >= 200 && r.statusCode < 300) return datos;
    throw ErrorDeApi(_mensajeDeError(datos, r.statusCode), r.statusCode);
  }

  static String _mensajeDeError(dynamic datos, int codigo) {
    if (datos is Map && datos['detalle'] is String) {
      return datos['detalle'] as String;
    }
    // Errores de validacion de DRF: {"campo": ["mensaje"]}
    if (datos is Map && datos.isNotEmpty) {
      final primero = datos.values.first;
      if (primero is List && primero.isNotEmpty) return '${primero.first}';
    }
    return switch (codigo) {
      401 => 'Tu sesión con el servidor no es válida.',
      404 => 'No se encontró en el servidor.',
      409 => 'Hubo un conflicto con otra operación. Intenta de nuevo.',
      _ => 'El servidor respondió con un error ($codigo).',
    };
  }
}

/// Error del API. Es un [ErrorDeDatos] para que las pantallas no distingan si
/// el problema vino del servidor o de SQLite; ademas guarda el codigo HTTP.
class ErrorDeApi extends ErrorDeDatos {
  /// 0 cuando ni siquiera hubo respuesta (sin red, servidor apagado).
  final int codigo;

  ErrorDeApi(super.mensaje, this.codigo, [super.causa]);

  bool get sinConexion => codigo == 0;
}
