import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../modelos/paseador.dart';

/// Archivo plano con la ultima lista de paseadores que mando el servidor.
///
/// Es un archivo de texto JSON en la carpeta privada de la app:
///
///   {
///     "guardado_en": "2026-11-29T20:15:00.000",
///     "servidor": "http://10.0.2.2:8000",
///     "paseadores": [ {"id": 1, "nombre": "Ana Sosa", ...}, ... ]
///   }
///
/// Para que existe si ya esta SQLite: guarda la respuesta del API TAL CUAL,
/// con la fecha en que se descargo. Si no hay red, el mapa se dibuja con este
/// archivo y le dice al usuario de cuando son los datos. SQLite guarda las
/// entidades con sus relaciones; este archivo guarda una "foto" de la ultima
/// respuesta del servidor.
class CachePaseadores {
  CachePaseadores._();

  static const _nombre = 'paseadores_cache.json';

  static Future<File> _archivo() async {
    final carpeta = await getApplicationDocumentsDirectory();
    return File(p.join(carpeta.path, _nombre));
  }

  /// Sobrescribe el archivo con la respuesta nueva del servidor.
  static Future<void> guardar(
    List<dynamic> jsonDelServidor,
    String servidor,
  ) async {
    try {
      final contenido = const JsonEncoder.withIndent('  ').convert({
        'guardado_en': DateTime.now().toIso8601String(),
        'servidor': servidor,
        'paseadores': jsonDelServidor,
      });
      // Se escribe en un archivo temporal y luego se renombra: si la app se
      // cierra a media escritura, el archivo bueno anterior sigue intacto.
      final destino = await _archivo();
      final temporal = File('${destino.path}.tmp');
      await temporal.writeAsString(contenido, flush: true);
      await temporal.rename(destino.path);
    } catch (e) {
      // No poder escribir la cache no debe impedir ver el mapa.
      developer.log('No se pudo escribir la cache', name: 'DogTrips', error: e);
    }
  }

  /// Lee el archivo. Devuelve null si no existe o si esta danado.
  static Future<(DateTime, List<Paseador>)?> leer() async {
    try {
      final archivo = await _archivo();
      if (!await archivo.exists()) return null;
      final datos =
          jsonDecode(await archivo.readAsString()) as Map<String, dynamic>;
      final lista = (datos['paseadores'] as List)
          .map((j) => Paseador.desdeJson(j as Map<String, dynamic>))
          .toList();
      return (DateTime.parse(datos['guardado_en'] as String), lista);
    } catch (e) {
      developer.log('Cache de paseadores ilegible', name: 'DogTrips', error: e);
      return null;
    }
  }
}
