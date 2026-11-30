import 'dart:developer' as developer;

import 'package:intl/intl.dart';

import '../modelos/dueno.dart';
import '../modelos/mascota.dart';
import '../modelos/paseador.dart';
import '../modelos/reserva.dart';
import 'api.dart';
import 'base_datos.dart';
import 'cache_paseadores.dart';

/// Coordina las dos fuentes de datos: el servidor (Api) y el telefono
/// (BaseDatos + CachePaseadores).
///
/// Analogia: el servidor es la oficina central de DogTrips y SQLite es la
/// libreta del dueno. Esta clase es quien llama a la oficina y apunta en la
/// libreta. Las pantallas solo hablan con ella.
///
/// Regla general:
///  - Lo que necesita GARANTIA del servidor (reservar, cancelar) se hace
///    primero en el servidor y, si sale bien, se apunta en el telefono. Sin
///    red no se puede reservar: nadie podria asegurar que el horario esta libre.
///  - Lo demas (mascotas, nombre) se guarda primero en el telefono y se sube
///    "si se puede". Si no hay red, se sube despues, al reservar.
class Sincronizador {
  Sincronizador._();
  static final Sincronizador instancia = Sincronizador._();

  final _bd = BaseDatos.instancia;
  final _api = Api.instancia;

  // ───────────────────────────────────────────────────────────────────────
  // Cuenta
  // ───────────────────────────────────────────────────────────────────────

  Future<void> _cargarToken() async {
    if (_api.token != null) return;
    _api.token = (await _bd.leerSesion())?.$2;
  }

  /// Registra al dueno en el servidor si todavia no lo esta.
  /// Lanza ErrorDeApi si no hay conexion.
  Future<void> _asegurarCuenta() async {
    await _cargarToken();
    if (_api.token != null) return;
    final dueno = await _bd.leerDueno();
    if (dueno == null) throw ErrorDeDatos('Primero registra tu nombre.');
    final r = await _api.post('duenos/', {'nombre': dueno.nombre}) as Map;
    await _bd.guardarSesion(r['id'] as int, r['token'] as String);
    _api.token = r['token'] as String;
  }

  /// Bienvenida: se guarda el nombre en el telefono y se intenta crear la
  /// cuenta en el servidor. Si no hay red, se creara al reservar.
  Future<void> registrarDueno(Dueno dueno) async {
    await _bd.guardarDueno(dueno);
    await _enSegundoPlano('registrar dueño', _asegurarCuenta);
  }

  Future<void> cambiarNombre(Dueno dueno) async {
    await _bd.guardarDueno(dueno);
    await _cargarToken();
    if (_api.token == null) return;
    await _enSegundoPlano(
      'cambiar nombre',
      () => _api.patch('duenos/yo/', {'nombre': dueno.nombre}),
    );
  }

  // ───────────────────────────────────────────────────────────────────────
  // Mascotas
  // ───────────────────────────────────────────────────────────────────────

  Future<Mascota> crearMascota(Mascota m) async {
    final local = await _bd.insertarMascota(m);
    await _enSegundoPlano('subir mascota', () async {
      await _asegurarCuenta();
      await _subirMascota(local);
    });
    return local;
  }

  Future<void> editarMascota(Mascota m) async {
    await _bd.actualizarMascota(m);
    final remotoId = (await _leerMascota(m.id!))?.remotoId;
    if (remotoId == null) return; // nunca se subio: se subira al reservar
    await _enSegundoPlano('editar mascota', () async {
      await _cargarToken();
      await _api.put('mascotas/$remotoId/', m.aJsonApi());
    });
  }

  Future<void> borrarMascota(Mascota m) async {
    await _bd.borrarMascota(m.id!);
    if (m.remotoId == null) return;
    // Si el perro ya tiene paseos en el servidor, este lo conserva como
    // historial (responde 409) y no pasa nada: en el telefono ya se borro.
    await _enSegundoPlano('borrar mascota', () async {
      await _cargarToken();
      await _api.delete('mascotas/${m.remotoId}/');
    });
  }

  /// Sube la mascota y devuelve el id que le dio el servidor.
  Future<int> _subirMascota(Mascota m) async {
    final r = await _api.post('mascotas/', m.aJsonApi()) as Map;
    final remotoId = r['id'] as int;
    await _bd.marcarMascotaSubida(m.id!, remotoId);
    return remotoId;
  }

  Future<Mascota?> _leerMascota(int id) async {
    final todas = await _bd.listarMascotas();
    return todas.where((x) => x.id == id).firstOrNull;
  }

  // ───────────────────────────────────────────────────────────────────────
  // Paseadores: servidor -> SQLite + archivo; sin red, archivo -> SQLite
  // ───────────────────────────────────────────────────────────────────────

  /// Paseadores ordenados por cercania, y un aviso si no vienen del servidor.
  Future<(List<Paseador>, String?)> paseadoresCercaDe(
    double lat,
    double lon,
  ) async {
    List<Paseador> lista;
    String? aviso;
    try {
      final json = await _api.get('paseadores/') as List;
      lista = json
          .map((j) => Paseador.desdeJson(j as Map<String, dynamic>))
          .toList();
      await _bd.guardarPaseadores(lista);
      await CachePaseadores.guardar(json, Api.urlBase);
    } on ErrorDeApi {
      final cache = await CachePaseadores.leer();
      if (cache != null) {
        final (fecha, guardados) = cache;
        lista = guardados;
        aviso =
            'Sin conexión: paseadores del '
            '${DateFormat("d MMM, HH:mm", 'es').format(fecha)}.';
      } else {
        lista = await _bd.listarPaseadores();
        aviso = 'Sin conexión: mostrando paseadores guardados.';
      }
    }
    double km(Paseador p) =>
        BaseDatos.distanciaKm(lat, lon, p.latitud, p.longitud);
    lista.sort((a, b) => km(a).compareTo(km(b)));
    return (lista, aviso);
  }

  // ───────────────────────────────────────────────────────────────────────
  // Reservas
  // ───────────────────────────────────────────────────────────────────────

  /// Reserva en el servidor y, si la acepta, la apunta en SQLite.
  ///
  /// El servidor puede responder 409 si el paseador ya tiene un paseo a esa
  /// hora (otro dueno gano el horario). Ese mensaje llega a la pantalla tal
  /// cual, como ErrorDeDatos.
  Future<Reserva> reservar(Reserva r, List<Mascota> perros) async {
    await _asegurarCuenta();
    try {
      return await _reservarEnServidor(r, perros);
    } on ErrorDeApi catch (e) {
      // 401: el servidor ya no reconoce el token (por ejemplo, se reinicio la
      // base). Se crea una cuenta nueva, se vuelven a subir los perros y se
      // intenta una vez mas.
      if (e.codigo != 401) rethrow;
      await _bd.olvidarServidor();
      _api.token = null;
      await _asegurarCuenta();
      final ids = {for (final p in perros) p.id};
      final frescos = (await _bd.listarMascotas())
          .where((m) => ids.contains(m.id))
          .toList();
      return await _reservarEnServidor(r, frescos);
    }
  }

  Future<Reserva> _reservarEnServidor(Reserva r, List<Mascota> perros) async {
    final idsRemotos = [
      for (final p in perros) p.remotoId ?? await _subirMascota(p),
    ];
    final resp = await _api.post('reservas/', r.aJsonApi(idsRemotos)) as Map;
    // Se guarda lo que dijo el servidor: su id, su estado y SU costo.
    final aceptada = r.copiarCon(
      remotoId: resp['id'] as int,
      estado: EstadoReserva.desdeTexto(resp['estado'] as String?),
      costoEstimado: (resp['costo'] as num).toDouble(),
    );
    return _bd.insertarReserva(aceptada, perros);
  }

  /// Trae del servidor el estado de las reservas y lo apunta en SQLite. Sin
  /// red, simplemente muestra lo que ya habia en el telefono.
  Future<List<ReservaCompleta>> listarReservas() async {
    await _cargarToken();
    if (_api.token != null) {
      await _enSegundoPlano('actualizar reservas', () async {
        final json = await _api.get('reservas/') as List;
        for (final j in json.cast<Map<String, dynamic>>()) {
          await _bd.actualizarEstadoPorRemoto(
            j['id'] as int,
            EstadoReserva.desdeTexto(j['estado'] as String?),
          );
        }
      });
    }
    return _bd.listarReservas();
  }

  /// Cancela primero en el servidor (libera el horario para otros duenos) y
  /// despues en el telefono. Las reservas viejas que nunca se subieron solo
  /// se cancelan en el telefono.
  Future<void> cancelarReserva(Reserva r) async {
    if (r.remotoId != null) {
      await _cargarToken();
      await _api.post('reservas/${r.remotoId}/cancelar/');
    }
    await _bd.cambiarEstadoReserva(r.id!, EstadoReserva.cancelada);
  }

  // ───────────────────────────────────────────────────────────────────────

  /// Ejecuta algo contra el servidor que NO debe bloquear al usuario: si
  /// falla (sin red, servidor apagado), se anota en la consola y se sigue.
  Future<void> _enSegundoPlano(
    String que,
    Future<void> Function() accion,
  ) async {
    try {
      await accion();
    } on ErrorDeDatos catch (e) {
      developer.log('No se pudo $que: ${e.mensaje}', name: 'DogTrips');
    }
  }
}
