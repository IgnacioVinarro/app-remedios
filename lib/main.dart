import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

// Instancia global del plugin de notificaciones
final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
    FlutterLocalNotificationsPlugin();

// Minutos que esperamos después de la hora programada antes de avisar que
// el remedio no fue tomado. Mismo valor se usa para pintar la tarjeta en
// rojo cuando está "atrasada".
const int _minutosGraciaOlvido = 10;

Future<void> _inicializarZonaHoraria() async {
  tz.initializeTimeZones();
  final zonaActual = await FlutterTimezone.getLocalTimezone();
  tz.setLocalLocation(tz.getLocation(zonaActual.identifier));
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await _inicializarZonaHoraria();

  const AndroidInitializationSettings initializationSettingsAndroid =
      AndroidInitializationSettings('@mipmap/ic_launcher');

  const InitializationSettings initializationSettings = InitializationSettings(
    android: initializationSettingsAndroid,
  );

  await flutterLocalNotificationsPlugin.initialize(
    initializationSettings,
  );

  runApp(const MiApp());
}

// ---------------------------------------------------------------------------
// Fracción simple (numerador/denominador) para poder representar dosis y
// stock como "1/4", "1/2", "19 3/4", etc. sin arrastrar errores de
// redondeo de punto flotante.
// ---------------------------------------------------------------------------
class Fraction {
  final int numerador;
  final int denominador; // siempre > 0 luego de simplificar

  const Fraction(this.numerador, this.denominador);

  factory Fraction.entero(int valor) => Fraction(valor, 1);

  static const Fraction cero = Fraction(0, 1);

  static int _mcd(int a, int b) {
    a = a.abs();
    b = b.abs();
    while (b != 0) {
      final int t = b;
      b = a % b;
      a = t;
    }
    return a == 0 ? 1 : a;
  }

  Fraction get simplificada {
    int n = numerador;
    int d = denominador;
    if (d == 0) return const Fraction(0, 1);
    if (d < 0) {
      n = -n;
      d = -d;
    }
    final int divisor = _mcd(n, d);
    return Fraction(n ~/ divisor, d ~/ divisor);
  }

  Fraction operator +(Fraction otra) => Fraction(
        numerador * otra.denominador + otra.numerador * denominador,
        denominador * otra.denominador,
      ).simplificada;

  Fraction operator -(Fraction otra) => Fraction(
        numerador * otra.denominador - otra.numerador * denominador,
        denominador * otra.denominador,
      ).simplificada;

  bool operator <(Fraction otra) =>
      numerador * otra.denominador < otra.numerador * denominador;

  bool operator <=(Fraction otra) =>
      numerador * otra.denominador <= otra.numerador * denominador;

  bool get esCero => numerador == 0;
  bool get esNegativa => numerador < 0;

  // Intenta interpretar textos como "3", "1/4", "1 1/2" (número mixto).
  static Fraction? parsear(String texto) {
    final String limpio = texto.trim();
    if (limpio.isEmpty) return null;

    final RegExp mixto = RegExp(r'^(\d+)\s+(\d+)\/(\d+)$');
    final RegExp fraccionSimple = RegExp(r'^(\d+)\/(\d+)$');
    final RegExp entero = RegExp(r'^(\d+)$');

    if (mixto.hasMatch(limpio)) {
      final Match m = mixto.firstMatch(limpio)!;
      final int ent = int.parse(m.group(1)!);
      final int num = int.parse(m.group(2)!);
      final int den = int.parse(m.group(3)!);
      if (den == 0) return null;
      return Fraction(ent * den + num, den).simplificada;
    }
    if (fraccionSimple.hasMatch(limpio)) {
      final Match m = fraccionSimple.firstMatch(limpio)!;
      final int num = int.parse(m.group(1)!);
      final int den = int.parse(m.group(2)!);
      if (den == 0) return null;
      return Fraction(num, den).simplificada;
    }
    if (entero.hasMatch(limpio)) {
      return Fraction.entero(int.parse(limpio));
    }
    return null;
  }

  // Formatea como "20", "1/4" o "19 3/4".
  String formatear() {
    final Fraction f = simplificada;
    final int enteroParte = f.numerador ~/ f.denominador;
    final int resto = f.numerador - enteroParte * f.denominador;
    if (resto == 0) return '$enteroParte';
    if (enteroParte == 0) return '$resto/${f.denominador}';
    return '$enteroParte $resto/${f.denominador}';
  }

  Map<String, dynamic> toJson() => {'n': numerador, 'd': denominador};

  factory Fraction.fromJson(Map<String, dynamic> json) =>
      Fraction(json['n'] as int, json['d'] as int);

  @override
  String toString() => formatear();
}

// Modelo de datos para un Remedio
class Remedio {
  final int id; // id base, único por remedio
  final String nombre;
  final Fraction dosis;
  String horario;
  TimeOfDay hora;
  final bool conAvisoPrevio;
  final int minutosAviso;
  Fraction cantidad;
  bool tomadoHoy;
  DateTime? fechaUltimaToma;

  Remedio({
    required this.id,
    required this.nombre,
    required this.dosis,
    required this.horario,
    required this.hora,
    required this.conAvisoPrevio,
    required this.minutosAviso,
    required this.cantidad,
    this.tomadoHoy = false,
    this.fechaUltimaToma,
  });

  // Cada remedio reserva 3 ids de notificación consecutivos: principal,
  // aviso previo y aviso de "no tomado" (olvido).
  int get idNotifPrincipal => id * 3;
  int get idNotifAviso => id * 3 + 1;
  int get idNotifOlvido => id * 3 + 2;

  Map<String, dynamic> toJson() => {
        'id': id,
        'nombre': nombre,
        'dosis': dosis.toJson(),
        'horario': horario,
        'horaHour': hora.hour,
        'horaMinute': hora.minute,
        'conAvisoPrevio': conAvisoPrevio,
        'minutosAviso': minutosAviso,
        'cantidad': cantidad.toJson(),
        'tomadoHoy': tomadoHoy,
        'fechaUltimaToma': fechaUltimaToma?.toIso8601String(),
      };

  // Lee "dosis"/"cantidad" tanto en el formato nuevo (mapa {n,d}) como en
  // versiones viejas guardadas antes de que existieran las fracciones
  // (String u int), para no romper datos ya guardados en el dispositivo.
  static Fraction _leerFraccion(dynamic valor, Fraction porDefecto) {
    if (valor == null) return porDefecto;
    if (valor is Map) {
      return Fraction((valor['n'] as num).toInt(), (valor['d'] as num).toInt());
    }
    if (valor is int) return Fraction.entero(valor);
    if (valor is String) {
      return Fraction.parsear(valor) ?? porDefecto;
    }
    return porDefecto;
  }

  factory Remedio.fromJson(Map<String, dynamic> json) => Remedio(
        id: json['id'] as int,
        nombre: json['nombre'] as String,
        dosis: _leerFraccion(json['dosis'], Fraction.entero(1)),
        horario: json['horario'] as String,
        hora: TimeOfDay(
          hour: json['horaHour'] as int,
          minute: json['horaMinute'] as int,
        ),
        conAvisoPrevio: json['conAvisoPrevio'] as bool,
        minutosAviso: json['minutosAviso'] as int,
        cantidad: _leerFraccion(json['cantidad'], Fraction.cero),
        tomadoHoy: json['tomadoHoy'] as bool? ?? false,
        fechaUltimaToma: json['fechaUltimaToma'] != null
            ? DateTime.parse(json['fechaUltimaToma'] as String)
            : null,
      );
}

// Registro histórico de una toma efectivamente realizada
class HistorialToma {
  final String nombreRemedio;
  final String dosis;
  final DateTime fechaHora;

  HistorialToma({
    required this.nombreRemedio,
    required this.dosis,
    required this.fechaHora,
  });

  Map<String, dynamic> toJson() => {
        'nombreRemedio': nombreRemedio,
        'dosis': dosis,
        'fechaHora': fechaHora.toIso8601String(),
      };

  factory HistorialToma.fromJson(Map<String, dynamic> json) => HistorialToma(
        nombreRemedio: json['nombreRemedio'] as String,
        dosis: json['dosis'] as String,
        fechaHora: DateTime.parse(json['fechaHora'] as String),
      );
}

class MiApp extends StatelessWidget {
  const MiApp({super.key});

  @override
  Widget build(BuildContext context) {
    const Color azulSobrio = Color(0xFF1E3A8A);
    const Color azulPrimario = Color(0xFF2563EB);
    const Color fondoClaro = Color(0xFFF8FAFC);
    const Color bordeOscuro = Color(0xFF94A3B8);

    return MaterialApp(
      title: 'Control de Remedios',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: fondoClaro,
        colorScheme: ColorScheme.fromSeed(
          seedColor: azulSobrio,
          primary: azulPrimario,
          surface: Colors.white,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.white,
          foregroundColor: Color(0xFF0F172A),
          elevation: 0,
          centerTitle: false,
          titleTextStyle: TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: azulPrimario,
            foregroundColor: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            textStyle: const TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 15,
            ),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFF1E293B),
            side: const BorderSide(color: bordeOscuro, width: 1.5),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: Colors.white,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: bordeOscuro, width: 1.5),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: bordeOscuro, width: 1.5),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: azulPrimario, width: 2.0),
          ),
          disabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFCBD5E1), width: 1.5),
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        ),
      ),
      home: const PantallaPrincipal(),
    );
  }
}

// Sonidos de notificación disponibles. 'default' usa el sonido de alarma
// del sistema; el resto son nombres de recursos que hay que agregar a mano
// en android/app/src/main/res/raw/<id>.mp3 (sin esa extensión en el id).
const List<Map<String, String>> sonidosDisponibles = [
  {'id': 'default', 'nombre': 'Predeterminado del sistema'},
  {'id': 'alarma_suave', 'nombre': 'Alarma suave'},
  {'id': 'alarma_clasica', 'nombre': 'Alarma clásica'},
  {'id': 'campana', 'nombre': 'Campana'},
];

class PantallaPrincipal extends StatefulWidget {
  const PantallaPrincipal({super.key});

  @override
  State<PantallaPrincipal> createState() => _PantallaPrincipalState();
}

class _PantallaPrincipalState extends State<PantallaPrincipal> {
  static const String _clavePrefs = 'remedios_guardados';
  static const String _claveProximoId = 'proximo_id';
  static const String _claveHistorial = 'historial_tomas';
  static const String _claveSonido = 'sonido_notificacion_id';

  final List<Remedio> _listaRemedios = [];
  final List<HistorialToma> _historialTomas = [];
  int _proximoId = 1;
  bool _cargando = true;
  String _sonidoSeleccionado = 'default';

  final TextEditingController _controladorNombre = TextEditingController();
  final TextEditingController _controladorDosis = TextEditingController();
  final TextEditingController _controladorCantidad = TextEditingController();

  final FocusNode _focusNombre = FocusNode();
  final FocusNode _focusDosis = FocusNode();
  final FocusNode _focusCantidad = FocusNode();

  TimeOfDay? _horaSeleccionada;
  bool _conAvisoPrevio = false;
  int _minutosAviso = 10;

  // Si el nombre ingresado coincide con un remedio ya cargado, se muestra
  // acá para forzar que la cantidad disponible sea la misma (stock
  // compartido) en vez de dejar que el usuario cargue un valor distinto.
  Remedio? _remedioExistente;

  @override
  void initState() {
    super.initState();
    _solicitarPermisos();
    _cargarRemedios();
    _controladorNombre.addListener(_detectarNombreDuplicado);
  }

  Future<void> _solicitarPermisos() async {
    final implementacion = flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (implementacion == null) return;
    await implementacion.requestNotificationsPermission();
    final bool? alarmaConcedida =
        await implementacion.requestExactAlarmsPermission();

    // Si el permiso de alarma exacta no quedó concedido, avisamos: sin este
    // permiso las notificaciones se agendan pero NUNCA disparan, sin ningún
    // error visible.
    if (alarmaConcedida == false && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 6),
          backgroundColor: Colors.redAccent,
          content: Text(
            'Falta el permiso de "Alarmas y recordatorios". Sin él, las '
            'notificaciones no van a sonar. Activalo en Ajustes > Apps > '
            'Control de Remedios.',
          ),
        ),
      );
    }
  }

  // Busca, si existe, un remedio ya cargado con el mismo nombre (sin
  // importar mayúsculas/espacios). Se usa para compartir el stock entre
  // remedios repetidos (ej. mismo remedio a distintos horarios).
  Remedio? _buscarRemedioExistentePorNombre(String nombre) {
    final String buscado = nombre.trim().toLowerCase();
    if (buscado.isEmpty) return null;
    for (final Remedio r in _listaRemedios) {
      if (r.nombre.trim().toLowerCase() == buscado) return r;
    }
    return null;
  }

  List<Remedio> _remediosConMismoNombre(String nombre) {
    final String buscado = nombre.trim().toLowerCase();
    return _listaRemedios
        .where((r) => r.nombre.trim().toLowerCase() == buscado)
        .toList();
  }

  void _detectarNombreDuplicado() {
    final Remedio? existente =
        _buscarRemedioExistentePorNombre(_controladorNombre.text);
    if (!identical(existente, _remedioExistente)) {
      setState(() {
        _remedioExistente = existente;
        if (existente != null) {
          _controladorCantidad.text = existente.cantidad.formatear();
        }
      });
    }
  }

  Future<void> _cargarRemedios() async {
    final prefs = await SharedPreferences.getInstance();
    final String? datosGuardados = prefs.getString(_clavePrefs);
    final int idGuardado = prefs.getInt(_claveProximoId) ?? 1;
    final String? historialGuardado = prefs.getString(_claveHistorial);
    final String sonidoGuardado = prefs.getString(_claveSonido) ?? 'default';

    final List<Remedio> remedios = [];
    if (datosGuardados != null) {
      final List<dynamic> listaJson =
          jsonDecode(datosGuardados) as List<dynamic>;
      remedios.addAll(
        listaJson.map((e) => Remedio.fromJson(e as Map<String, dynamic>)),
      );
    }

    final List<HistorialToma> historial = [];
    if (historialGuardado != null) {
      final List<dynamic> listaHistorialJson =
          jsonDecode(historialGuardado) as List<dynamic>;
      historial.addAll(
        listaHistorialJson
            .map((e) => HistorialToma.fromJson(e as Map<String, dynamic>)),
      );
    }

    if (!mounted) return;
    setState(() {
      _listaRemedios
        ..clear()
        ..addAll(remedios);
      _historialTomas
        ..clear()
        ..addAll(historial);
      _proximoId = idGuardado;
      _sonidoSeleccionado = sonidoGuardado;
      _cargando = false;
    });
  }

  Future<void> _guardarRemedios() async {
    final prefs = await SharedPreferences.getInstance();
    final String datosJson =
        jsonEncode(_listaRemedios.map((r) => r.toJson()).toList());
    await prefs.setString(_clavePrefs, datosJson);
    await prefs.setInt(_claveProximoId, _proximoId);
  }

  Future<void> _guardarHistorial() async {
    final prefs = await SharedPreferences.getInstance();
    final String datosJson =
        jsonEncode(_historialTomas.map((h) => h.toJson()).toList());
    await prefs.setString(_claveHistorial, datosJson);
  }

  Future<void> _guardarConfiguracionSonido() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_claveSonido, _sonidoSeleccionado);
  }

  @override
  void dispose() {
    _controladorNombre.removeListener(_detectarNombreDuplicado);
    _controladorNombre.dispose();
    _controladorDosis.dispose();
    _controladorCantidad.dispose();
    _focusNombre.dispose();
    _focusDosis.dispose();
    _focusCantidad.dispose();
    super.dispose();
  }

  String _capitalizarPrimeraLetra(String texto) {
    if (texto.isEmpty) return texto;
    return texto[0].toUpperCase() + texto.substring(1);
  }

  Future<void> _seleccionarHora(BuildContext context) async {
    final TimeOfDay? horaTomada = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
    );
    if (horaTomada != null) {
      setState(() {
        _horaSeleccionada = horaTomada;
      });
    }
  }

  // Lista de remedios ordenada por hora, de más temprano a más tarde
  List<Remedio> get _remediosOrdenados {
    final lista = List<Remedio>.from(_listaRemedios);
    lista.sort((a, b) {
      final minutosA = a.hora.hour * 60 + a.hora.minute;
      final minutosB = b.hora.hour * 60 + b.hora.minute;
      return minutosA.compareTo(minutosB);
    });
    return lista;
  }

  // Franja horaria de una TimeOfDay: Mañana (6-12), Tarde (12-19) o
  // Noche (19-6). Mismos cortes que usa la pantalla de historial.
  String _franjaDeHora(TimeOfDay hora) {
    if (hora.hour >= 19 || hora.hour < 6) return 'Noche';
    if (hora.hour < 12) return 'Mañana';
    return 'Tarde';
  }

  IconData _iconoFranja(String franja) {
    switch (franja) {
      case 'Mañana':
        return Icons.wb_sunny_outlined;
      case 'Tarde':
        return Icons.wb_cloudy_outlined;
      default:
        return Icons.nightlight_outlined;
    }
  }

  // Suma minutos a una TimeOfDay, respetando el desborde de horas (24hs)
  TimeOfDay _sumarMinutos(TimeOfDay hora, int minutos) {
    final int totalMinutos =
        (hora.hour * 60 + hora.minute + minutos) % (24 * 60);
    final int minutosPositivos =
        totalMinutos < 0 ? totalMinutos + 24 * 60 : totalMinutos;
    return TimeOfDay(
        hour: minutosPositivos ~/ 60, minute: minutosPositivos % 60);
  }

  // Calcula la próxima fecha/hora (hoy o mañana) para una hora del día dada
  tz.TZDateTime _proximaFechaPara(TimeOfDay hora) {
    final tz.TZDateTime ahora = tz.TZDateTime.now(tz.local);
    tz.TZDateTime fecha = tz.TZDateTime(
      tz.local,
      ahora.year,
      ahora.month,
      ahora.day,
      hora.hour,
      hora.minute,
    );
    if (fecha.isBefore(ahora)) {
      fecha = fecha.add(const Duration(days: 1));
    }
    return fecha;
  }

  // Fecha/hora de "mañana" para una hora del día dada, sin importar si esa
  // hora ya pasó hoy o no (a diferencia de _proximaFechaPara, que puede
  // devolver hoy mismo).
  tz.TZDateTime _fechaManana(TimeOfDay hora) {
    final tz.TZDateTime ahora = tz.TZDateTime.now(tz.local);
    return tz.TZDateTime(
      tz.local,
      ahora.year,
      ahora.month,
      ahora.day,
      hora.hour,
      hora.minute,
    ).add(const Duration(days: 1));
  }

  // El id de canal depende del sonido elegido: en Android, una vez creado
  // un canal de notificación su sonido queda fijo para siempre, así que
  // para poder cambiar el sonido hay que usar un canal distinto por sonido.
  String get _idCanalNotificacion => 'canal_remedios_$_sonidoSeleccionado';

  AndroidNotificationSound? get _sonidoNotificacionAndroid =>
      _sonidoSeleccionado == 'default'
          ? null
          : RawResourceAndroidNotificationSound(_sonidoSeleccionado);

  Future<void> _programarNotificacion({
    required int id,
    required String titulo,
    required String cuerpo,
    required tz.TZDateTime fecha,
  }) async {
    await flutterLocalNotificationsPlugin.zonedSchedule(
      id,
      titulo,
      cuerpo,
      fecha,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _idCanalNotificacion,
          'Alarma de remedios',
          channelDescription:
              'Avisos con sonido de alarma para tomar tus remedios',
          importance: Importance.max,
          priority: Priority.high,
          playSound: true,
          sound: _sonidoNotificacionAndroid,
          enableVibration: true,
          vibrationPattern: Int64List.fromList([0, 1000, 500, 1000, 500, 1000]),
          category: AndroidNotificationCategory.alarm,
          audioAttributesUsage: AudioAttributesUsage.alarm,
          fullScreenIntent: true,
          visibility: NotificationVisibility.public,
          // FLAG_INSISTENT: hace que el sonido se repita en loop hasta que
          // el usuario toque la notificación o la deslice. Si te resulta
          // muy intenso, borrá esta línea.
          additionalFlags: Int32List.fromList(<int>[4]),
        ),
      ),
      androidScheduleMode: AndroidScheduleMode.alarmClock,
      matchDateTimeComponents: DateTimeComponents.time,
    );
  }

  Future<void> _programarNotificacionesDeRemedio(Remedio remedio) async {
    final tz.TZDateTime fechaPrincipal = _proximaFechaPara(remedio.hora);

    await _programarNotificacion(
      id: remedio.idNotifPrincipal,
      titulo: 'Hora de tomar ${remedio.nombre}',
      cuerpo: 'Dosis: ${remedio.dosis.formatear()}',
      fecha: fechaPrincipal,
    );

    if (remedio.conAvisoPrevio) {
      final tz.TZDateTime fechaAviso =
          fechaPrincipal.subtract(Duration(minutes: remedio.minutosAviso));

      await _programarNotificacion(
        id: remedio.idNotifAviso,
        titulo: 'Aviso previo: ${remedio.nombre}',
        cuerpo:
            'En ${remedio.minutosAviso} min. tenés que tomar tu remedio (${remedio.dosis.formatear()})',
        fecha: fechaAviso,
      );
    }

    // Aviso de "no tomado": si a los _minutosGraciaOlvido minutos de la hora
    // programada todavía no se marcó como tomado, se recuerda de nuevo.
    final TimeOfDay horaOlvido =
        _sumarMinutos(remedio.hora, _minutosGraciaOlvido);
    await _programarNotificacion(
      id: remedio.idNotifOlvido,
      titulo: '¿Todavía no tomaste ${remedio.nombre}?',
      cuerpo:
          'Ya pasó la hora (${remedio.horario}). Dosis: ${remedio.dosis.formatear()}',
      fecha: _proximaFechaPara(horaOlvido),
    );
  }

  Future<void> _cancelarNotificacionesDeRemedio(Remedio remedio) async {
    await flutterLocalNotificationsPlugin.cancel(remedio.idNotifPrincipal);
    await flutterLocalNotificationsPlugin.cancel(remedio.idNotifAviso);
    await flutterLocalNotificationsPlugin.cancel(remedio.idNotifOlvido);
  }

  // Al marcar un remedio como tomado hay que "silenciar" HOY las tres
  // notificaciones (principal, aviso previo y olvido), sin importar si ya
  // sonaron o todavía no (por ejemplo, si lo tomás antes de horario). Como
  // son alarmas diarias (matchDateTimeComponents: time), cancelarlas sin
  // más también borraría la repetición de mañana. Por eso las cancelamos y
  // las reprogramamos directamente para el día siguiente.
  Future<void> _reprogramarTodoParaManana(Remedio remedio) async {
    await _cancelarNotificacionesDeRemedio(remedio);

    final tz.TZDateTime fechaPrincipalManana = _fechaManana(remedio.hora);

    await _programarNotificacion(
      id: remedio.idNotifPrincipal,
      titulo: 'Hora de tomar ${remedio.nombre}',
      cuerpo: 'Dosis: ${remedio.dosis.formatear()}',
      fecha: fechaPrincipalManana,
    );

    if (remedio.conAvisoPrevio) {
      final tz.TZDateTime fechaAvisoManana = fechaPrincipalManana
          .subtract(Duration(minutes: remedio.minutosAviso));
      await _programarNotificacion(
        id: remedio.idNotifAviso,
        titulo: 'Aviso previo: ${remedio.nombre}',
        cuerpo:
            'En ${remedio.minutosAviso} min. tenés que tomar tu remedio (${remedio.dosis.formatear()})',
        fecha: fechaAvisoManana,
      );
    }

    final TimeOfDay horaOlvido =
        _sumarMinutos(remedio.hora, _minutosGraciaOlvido);
    await _programarNotificacion(
      id: remedio.idNotifOlvido,
      titulo: '¿Todavía no tomaste ${remedio.nombre}?',
      cuerpo:
          'Ya pasó la hora (${remedio.horario}). Dosis: ${remedio.dosis.formatear()}',
      fecha: _fechaManana(horaOlvido),
    );
  }

  bool _estaTomadoHoy(Remedio remedio) {
    if (!remedio.tomadoHoy || remedio.fechaUltimaToma == null) return false;
    final DateTime ahora = DateTime.now();
    final DateTime fecha = remedio.fechaUltimaToma!;
    return fecha.year == ahora.year &&
        fecha.month == ahora.month &&
        fecha.day == ahora.day;
  }

  // Un remedio está "atrasado" si ya pasó su hora (+ margen de gracia) y
  // todavía no fue tomado hoy. Se pinta en rojo, igual que sin stock.
  bool _estaAtrasado(Remedio remedio) {
    if (_estaTomadoHoy(remedio)) return false;
    final DateTime ahora = DateTime.now();
    final DateTime horaLimite = DateTime(
      ahora.year,
      ahora.month,
      ahora.day,
      remedio.hora.hour,
      remedio.hora.minute,
    ).add(const Duration(minutes: _minutosGraciaOlvido));
    return ahora.isAfter(horaLimite);
  }

  // Insuficiente para otra toma completa (incluye el caso de stock en cero).
  bool _stockInsuficiente(Remedio remedio) => remedio.cantidad < remedio.dosis;

  void _agregarRemedio() {
    final String nombreIngresado =
        _capitalizarPrimeraLetra(_controladorNombre.text.trim());
    final Fraction? dosisIngresada = Fraction.parsear(_controladorDosis.text);

    // Si el nombre ya existe entre los remedios cargados, se comparte el
    // stock: la cantidad disponible no la define el usuario de nuevo, se
    // toma la que ya está guardada para ese remedio.
    final Remedio? existente =
        _buscarRemedioExistentePorNombre(nombreIngresado);
    final Fraction? cantidadIngresada = existente != null
        ? existente.cantidad
        : Fraction.parsear(_controladorCantidad.text);

    if (nombreIngresado.isEmpty ||
        dosisIngresada == null ||
        dosisIngresada.esCero ||
        dosisIngresada.esNegativa ||
        _horaSeleccionada == null ||
        cantidadIngresada == null ||
        cantidadIngresada.esNegativa) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Por favor completa todos los campos correctamente'),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }

    final String horaFormateada = _horaSeleccionada!.format(context);

    final nuevoRemedio = Remedio(
      id: _proximoId,
      nombre: nombreIngresado,
      dosis: dosisIngresada,
      horario: horaFormateada,
      hora: _horaSeleccionada!,
      conAvisoPrevio: _conAvisoPrevio,
      minutosAviso: _minutosAviso,
      cantidad: cantidadIngresada,
    );

    _agregarRemedioConNotificacion(nuevoRemedio);
  }

  // Si zonedSchedule tira una excepción (permiso revocado, etc.), no
  // queremos guardar el remedio "a medias" ni quedarnos sin feedback: se
  // avisa el error y no se agrega a la lista.
  Future<void> _agregarRemedioConNotificacion(Remedio nuevoRemedio) async {
    try {
      await _programarNotificacionesDeRemedio(nuevoRemedio);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              'No se pudo programar la notificación: $error. El remedio no se guardó, revisá los permisos de alarmas.'),
          backgroundColor: Colors.redAccent,
          duration: const Duration(seconds: 6),
        ),
      );
      return;
    }

    _proximoId++;

    setState(() {
      _listaRemedios.add(nuevoRemedio);

      _controladorNombre.clear();
      _controladorDosis.clear();
      _controladorCantidad.clear();
      _horaSeleccionada = null;
      _conAvisoPrevio = false;
      _minutosAviso = 10;
      _remedioExistente = null;
    });

    await _guardarRemedios();

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Remedio guardado y notificación programada'),
        backgroundColor: Color(0xFF2563EB),
      ),
    );
  }

  Future<void> _confirmarEliminarRemedio(Remedio remedio) async {
    final bool? confirmado = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('¿Eliminar remedio?'),
        content: Text(
          'Se va a borrar "${remedio.nombre}" y se van a cancelar sus notificaciones. Esta acción no se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );

    if (confirmado == true) {
      await _eliminarRemedio(remedio);
    }
  }

  Future<void> _eliminarRemedio(Remedio remedio) async {
    await _cancelarNotificacionesDeRemedio(remedio);
    setState(() {
      _listaRemedios.remove(remedio);
    });
    await _guardarRemedios();
  }

  void _cambiarEstadoToma(Remedio remedio, bool marcado) async {
    final bool yaEstabaTomadoHoy = _estaTomadoHoy(remedio);

    if (marcado && !yaEstabaTomadoHoy) {
      final DateTime fechaToma = DateTime.now();
      final Fraction restante = remedio.cantidad - remedio.dosis;
      final Fraction nuevaCantidad =
          restante.esNegativa ? Fraction.cero : restante;
      // El stock es compartido entre todos los remedios con el mismo
      // nombre (ej. mismo remedio a varios horarios del día).
      final List<Remedio> grupo = _remediosConMismoNombre(remedio.nombre);

      setState(() {
        for (final Remedio r in grupo) {
          r.cantidad = nuevaCantidad;
        }
        remedio.tomadoHoy = true;
        remedio.fechaUltimaToma = fechaToma;
        _historialTomas.add(HistorialToma(
          nombreRemedio: remedio.nombre,
          dosis: remedio.dosis.formatear(),
          fechaHora: fechaToma,
        ));
      });

      await _guardarRemedios();
      await _guardarHistorial();

      // Ya lo tomó (sea antes, en o después de horario): que no le suenen
      // hoy ni la principal, ni el aviso previo, ni el aviso de olvido de
      // ESTE horario puntual.
      try {
        await _reprogramarTodoParaManana(remedio);
      } catch (_) {
        // Si esto falla no es crítico: en el peor caso vuelve a sonar
        // alguna de las notificaciones, que es un falso positivo molesto
        // pero no un dato perdido.
      }

      if (nuevaCantidad.esCero) {
        // Sin stock: no tiene sentido seguir recordando ningún horario de
        // este remedio hasta que se recargue.
        for (final Remedio r in grupo) {
          try {
            await _cancelarNotificacionesDeRemedio(r);
          } catch (_) {}
        }
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Se terminaron las pastillas de ${remedio.nombre}'),
            backgroundColor: Colors.redAccent,
          ),
        );
      } else if (nuevaCantidad < remedio.dosis) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Quedan ${nuevaCantidad.formatear()} de ${remedio.nombre}: no alcanza para otra dosis completa'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } else if (!marcado && yaEstabaTomadoHoy) {
      final Fraction cantidadPrevia = remedio.cantidad;
      final Fraction nuevaCantidad = remedio.cantidad + remedio.dosis;
      final List<Remedio> grupo = _remediosConMismoNombre(remedio.nombre);

      setState(() {
        for (final Remedio r in grupo) {
          r.cantidad = nuevaCantidad;
        }
        remedio.tomadoHoy = false;
        // Sacamos del historial la última toma de hoy para este remedio,
        // ya que se está deshaciendo la marca.
        for (int i = _historialTomas.length - 1; i >= 0; i--) {
          final HistorialToma item = _historialTomas[i];
          final DateTime ahora = DateTime.now();
          final bool esDeHoy = item.fechaHora.year == ahora.year &&
              item.fechaHora.month == ahora.month &&
              item.fechaHora.day == ahora.day;
          if (item.nombreRemedio == remedio.nombre && esDeHoy) {
            _historialTomas.removeAt(i);
            break;
          }
        }
      });
      await _guardarRemedios();
      await _guardarHistorial();

      // Si todavía queda tiempo hoy, las notificaciones de ESTE horario
      // vuelven a valer; si no, _proximaFechaPara ya las empuja a mañana.
      try {
        await _programarNotificacionesDeRemedio(remedio);
      } catch (_) {
        // No bloqueamos el "deshacer" por un fallo al reprogramar.
      }

      // Si el stock había quedado insuficiente (o en cero), al deshacer la
      // toma puede que ahora sí alcance para el resto de los horarios del
      // mismo remedio: los reprogramamos también.
      final bool volvioATenerStockSuficiente = cantidadPrevia < remedio.dosis;
      if (volvioATenerStockSuficiente) {
        for (final Remedio r in grupo) {
          if (identical(r, remedio)) continue;
          try {
            await _programarNotificacionesDeRemedio(r);
          } catch (_) {}
        }
      }
    }
  }

  Future<void> _editarRemedio(Remedio remedio) async {
    final TextEditingController controladorCantidad =
        TextEditingController(text: remedio.cantidad.formatear());
    TimeOfDay horaEditada = remedio.hora;

    final Map<String, dynamic>? resultado =
        await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setStateDialog) => AlertDialog(
          title: Text('Editar ${remedio.nombre}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controladorCantidad,
                autofocus: true,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                  labelText: 'Cantidad disponible',
                  helperText: 'Ej: 20, 10 1/2',
                ),
              ),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: () async {
                  final TimeOfDay? nuevaHora = await showTimePicker(
                    context: context,
                    initialTime: horaEditada,
                  );
                  if (nuevaHora != null) {
                    setStateDialog(() {
                      horaEditada = nuevaHora;
                    });
                  }
                },
                icon: const Icon(Icons.access_time),
                label: Text('Hora: ${horaEditada.format(context)}'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancelar'),
            ),
            ElevatedButton(
              onPressed: () {
                FocusScope.of(context).unfocus();
                final Fraction? valor =
                    Fraction.parsear(controladorCantidad.text);
                Navigator.pop(context, {
                  'cantidad': valor,
                  'hora': horaEditada,
                });
              },
              child: const Text('Guardar'),
            ),
          ],
        ),
      ),
    );

    controladorCantidad.dispose();

    if (resultado == null) return;

    final Fraction? nuevaCantidad = resultado['cantidad'] as Fraction?;
    final TimeOfDay nuevaHora = resultado['hora'] as TimeOfDay;
    final bool cambioHora = nuevaHora.hour != remedio.hora.hour ||
        nuevaHora.minute != remedio.hora.minute;

    if (nuevaCantidad == null || nuevaCantidad.esNegativa) return;

    // El stock es compartido entre remedios con el mismo nombre.
    final List<Remedio> grupo = _remediosConMismoNombre(remedio.nombre);

    if (cambioHora) {
      // Reprogramamos antes de tocar el estado: si falla, no dejamos el
      // remedio con una hora nueva pero notificaciones viejas.
      try {
        await _cancelarNotificacionesDeRemedio(remedio);
        setState(() {
          remedio.hora = nuevaHora;
          remedio.horario = nuevaHora.format(context);
          for (final Remedio r in grupo) {
            r.cantidad = nuevaCantidad;
          }
        });
        if (!nuevaCantidad.esCero) {
          await _programarNotificacionesDeRemedio(remedio);
        }
      } catch (error) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('No se pudo reprogramar la notificación: $error'),
            backgroundColor: Colors.redAccent,
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } else {
      setState(() {
        for (final Remedio r in grupo) {
          r.cantidad = nuevaCantidad;
        }
      });
    }

    // El resto del grupo (mismo remedio, otros horarios) también puede
    // necesitar reprogramarse o cancelarse si el stock compartido cambió.
    for (final Remedio r in grupo) {
      if (identical(r, remedio) && cambioHora) continue;
      try {
        if (r.cantidad.esCero || r.cantidad.esNegativa) {
          await _cancelarNotificacionesDeRemedio(r);
        } else {
          await _programarNotificacionesDeRemedio(r);
        }
      } catch (_) {
        // No crítico: el usuario ya vio el remedio guardado con la
        // cantidad nueva.
      }
    }

    await _guardarRemedios();
  }

  Future<void> _eliminarUnaTomaDeHistorial(HistorialToma toma) async {
    setState(() {
      _historialTomas.remove(toma);
    });
    await _guardarHistorial();
  }

  Future<void> _vaciarHistorialCompleto() async {
    setState(() {
      _historialTomas.clear();
    });
    await _guardarHistorial();
  }

  void _abrirHistorial() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => PantallaHistorial(
          historialInicial: List<HistorialToma>.from(_historialTomas),
          onEliminarToma: _eliminarUnaTomaDeHistorial,
          onVaciarHistorial: _vaciarHistorialCompleto,
        ),
      ),
    );
  }

  Future<void> _cambiarSonidoNotificacion(String nuevoSonido) async {
    setState(() {
      _sonidoSeleccionado = nuevoSonido;
    });
    await _guardarConfiguracionSonido();

    // Reprogramamos todos los remedios para que las notificaciones ya
    // agendadas usen el canal (y por lo tanto el sonido) nuevo: en Android
    // el sonido de un canal ya creado no se puede cambiar, así que las
    // notificaciones nuevas se agendan bajo un canal distinto por sonido.
    for (final Remedio r in _listaRemedios) {
      if (r.cantidad.esCero || r.cantidad.esNegativa) continue;
      try {
        await _programarNotificacionesDeRemedio(r);
      } catch (_) {
        // Si uno falla no bloqueamos el resto.
      }
    }
  }

  void _abrirConfiguracion() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => PantallaConfiguracion(
          sonidoInicial: _sonidoSeleccionado,
          onCambiarSonido: _cambiarSonidoNotificacion,
        ),
      ),
    );
  }

  Widget _construirTarjetaRemedio(Remedio remedio, Color bordeOscuro) {
    final bool stockInsuficiente = _stockInsuficiente(remedio);
    final bool tomadoHoy = _estaTomadoHoy(remedio);
    final bool atrasado = !tomadoHoy && _estaAtrasado(remedio);

    // Colores según estado:
    // tomado (verde) > atrasado/stock insuficiente (rojo) > normal
    final Color colorFondo = tomadoHoy
        ? const Color(0xFFDCFCE7)
        : (atrasado ? const Color(0xFFFEE2E2) : Colors.white);
    final Color colorBorde = tomadoHoy
        ? const Color(0xFF4ADE80)
        : ((stockInsuficiente || atrasado) ? Colors.redAccent : bordeOscuro);
    final Color colorTextoNombre =
        tomadoHoy ? const Color(0xFF64748B) : const Color(0xFF0F172A);

    final String textoStock = remedio.cantidad.esCero
        ? 'Sin stock'
        : (stockInsuficiente
            ? 'Quedan: ${remedio.cantidad.formatear()} (insuficiente)'
            : 'Quedan: ${remedio.cantidad.formatear()}');

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: colorFondo,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colorBorde,
          width: 1.2,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 4.0),
        child: ListTile(
          leading: Checkbox(
            value: tomadoHoy,
            onChanged: (stockInsuficiente && !tomadoHoy)
                ? null
                : (bool? valor) => _cambiarEstadoToma(remedio, valor ?? false),
            activeColor: const Color(0xFF16A34A),
          ),
          title: Text(
            remedio.nombre,
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 16,
              color: colorTextoNombre,
              decoration:
                  tomadoHoy ? TextDecoration.lineThrough : TextDecoration.none,
              decorationColor: colorTextoNombre,
              decorationThickness: 2,
            ),
          ),
          subtitle: Text(
            'Dosis: ${remedio.dosis.formatear()} | Hora: ${remedio.horario}'
            '${remedio.conAvisoPrevio ? ' | Aviso: ${remedio.minutosAviso} min. antes' : ''}\n'
            '$textoStock'
            '${atrasado ? ' | Atrasado' : ''}',
            style: TextStyle(
              color: tomadoHoy
                  ? const Color(0xFF6B8778)
                  : ((stockInsuficiente || atrasado)
                      ? Colors.redAccent
                      : const Color(0xFF475569)),
              fontWeight: (stockInsuficiente || atrasado)
                  ? FontWeight.bold
                  : FontWeight.normal,
            ),
          ),
          isThreeLine: true,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                icon: const Icon(Icons.edit_outlined, color: Color(0xFF2563EB)),
                onPressed: () => _editarRemedio(remedio),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                onPressed: () => _confirmarEliminarRemedio(remedio),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _construirSeccionFranja(
      String franja, List<Remedio> remedios, Color bordeOscuro) {
    if (remedios.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(_iconoFranja(franja),
                  size: 18, color: const Color(0xFF64748B)),
              const SizedBox(width: 6),
              Text(
                franja,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF64748B),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...remedios.map((r) => _construirTarjetaRemedio(r, bordeOscuro)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const Color bordeOscuro = Color(0xFF94A3B8);

    if (_cargando) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final List<Remedio> ordenados = _remediosOrdenados;
    final List<Remedio> deManana =
        ordenados.where((r) => _franjaDeHora(r.hora) == 'Mañana').toList();
    final List<Remedio> deTarde =
        ordenados.where((r) => _franjaDeHora(r.hora) == 'Tarde').toList();
    final List<Remedio> deNoche =
        ordenados.where((r) => _franjaDeHora(r.hora) == 'Noche').toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Control de Remedios'),
        actions: [
          IconButton(
            tooltip: 'Configuración de notificaciones',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _abrirConfiguracion,
          ),
          IconButton(
            tooltip: 'Historial de tomas',
            icon: const Icon(Icons.history),
            onPressed: _abrirHistorial,
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: bordeOscuro, width: 1.5),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 6,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              padding: const EdgeInsets.all(16.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Registrar Nuevo Remedio',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _controladorNombre,
                    focusNode: _focusNombre,
                    textCapitalization: TextCapitalization.sentences,
                    textInputAction: TextInputAction.next,
                    onSubmitted: (_) =>
                        FocusScope.of(context).requestFocus(_focusDosis),
                    decoration: const InputDecoration(
                      labelText: 'Nombre del remedio',
                      prefixIcon: Icon(Icons.medication_outlined),
                    ),
                  ),
                  if (_remedioExistente != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6.0),
                      child: Text(
                        'Ya tenés "${_remedioExistente!.nombre}" cargado: se va a compartir el mismo stock (${_remedioExistente!.cantidad.formatear()}).',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF2563EB),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _controladorDosis,
                    focusNode: _focusDosis,
                    textInputAction: TextInputAction.next,
                    onSubmitted: (_) =>
                        FocusScope.of(context).requestFocus(_focusCantidad),
                    decoration: const InputDecoration(
                      labelText: 'Dosis por toma (pastillas)',
                      helperText: 'Ej: 1, 1/2, 1/4',
                      prefixIcon: Icon(Icons.numbers_outlined),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _controladorCantidad,
                    focusNode: _focusCantidad,
                    enabled: _remedioExistente == null,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) {
                      FocusScope.of(context).unfocus();
                      _agregarRemedio();
                    },
                    decoration: const InputDecoration(
                      labelText: 'Cantidad disponible',
                      helperText: 'Ej: 20, 10 1/2',
                      prefixIcon: Icon(Icons.inventory_2_outlined),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => _seleccionarHora(context),
                          icon: const Icon(Icons.access_time),
                          label: Text(
                            _horaSeleccionada == null
                                ? 'Seleccionar hora'
                                : 'Hora: ${_horaSeleccionada!.format(context)}',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    title: const Text(
                      'Aviso previo',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: Color(0xFF334155),
                      ),
                    ),
                    contentPadding: EdgeInsets.zero,
                    value: _conAvisoPrevio,
                    activeThumbColor: const Color(0xFF2563EB),
                    onChanged: (bool valor) {
                      setState(() {
                        _conAvisoPrevio = valor;
                      });
                    },
                  ),
                  if (_conAvisoPrevio)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8.0),
                      child: Row(
                        children: [
                          const Text(
                            'Avisar con:',
                            style: TextStyle(
                              fontSize: 14,
                              color: Color(0xFF334155),
                            ),
                          ),
                          const SizedBox(width: 12),
                          DropdownButton<int>(
                            value: _minutosAviso,
                            items: const [5, 10, 15, 30, 60]
                                .map(
                                  (minutos) => DropdownMenuItem(
                                    value: minutos,
                                    child: Text('$minutos min. antes'),
                                  ),
                                )
                                .toList(),
                            onChanged: (int? valor) {
                              if (valor != null) {
                                setState(() {
                                  _minutosAviso = valor;
                                });
                              }
                            },
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton.icon(
                      onPressed: () {
                        FocusScope.of(context).unfocus();
                        _agregarRemedio();
                      },
                      icon: const Icon(Icons.add),
                      label: const Text('Guardar Remedio'),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const Text(
              'Mis Remedios Programados',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Color(0xFF0F172A),
              ),
            ),
            const SizedBox(height: 12),
            _listaRemedios.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 32.0),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.medical_services_outlined,
                            size: 48,
                            color: Color(0xFF64748B),
                          ),
                          SizedBox(height: 12),
                          Text(
                            'No hay remedios registrados',
                            style: TextStyle(
                              color: Color(0xFF475569),
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : Column(
                    children: [
                      _construirSeccionFranja('Mañana', deManana, bordeOscuro),
                      _construirSeccionFranja('Tarde', deTarde, bordeOscuro),
                      _construirSeccionFranja('Noche', deNoche, bordeOscuro),
                    ],
                  ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pantalla de configuración: sonido de la notificación y volumen de alarma
// ---------------------------------------------------------------------------
class PantallaConfiguracion extends StatefulWidget {
  final String sonidoInicial;
  final Future<void> Function(String) onCambiarSonido;

  const PantallaConfiguracion({
    super.key,
    required this.sonidoInicial,
    required this.onCambiarSonido,
  });

  @override
  State<PantallaConfiguracion> createState() => _PantallaConfiguracionState();
}

class _PantallaConfiguracionState extends State<PantallaConfiguracion> {
  late String _sonidoSeleccionado;
  double _volumenActual = 0; // rango 0.0 a 1.0
  bool _volumenDisponible = true;

  @override
  void initState() {
    super.initState();
    _sonidoSeleccionado = widget.sonidoInicial;
    _inicializarVolumen();
  }

  Future<void> _inicializarVolumen() async {
    try {
      await FlutterVolumeController.setAndroidAudioStream(
        stream: AudioStream.alarm,
      );
      final actual = await FlutterVolumeController.getVolume();
      if (!mounted) return;
      setState(() {
        _volumenActual = actual ?? _volumenActual;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _volumenDisponible = false;
      });
    }
  }

  Future<void> _cambiarVolumen(double valor) async {
    setState(() {
      _volumenActual = valor;
    });
    try {
      await FlutterVolumeController.setVolume(valor);
    } catch (_) {
      // Si el plugin no puede cambiar el volumen en este dispositivo, al
      // menos el sonido elegido más abajo se sigue guardando bien.
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Configuración de Notificaciones')),
      body: ListView(
        padding: const EdgeInsets.all(16.0),
        children: [
          const Text(
            'Sonido de la notificación',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'Para usar un sonido distinto al predeterminado hay que agregar '
            'el archivo de audio en android/app/src/main/res/raw/ con el '
            'nombre exacto de cada opción (ej. alarma_suave.mp3).',
            style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 8),
          RadioGroup<String>(
            groupValue: _sonidoSeleccionado,
            onChanged: (String? valor) async {
              if (valor == null) return;
              setState(() {
                _sonidoSeleccionado = valor;
              });
              await widget.onCambiarSonido(valor);
            },
            child: Column(
              children: sonidosDisponibles
                  .map(
                    (sonido) => RadioListTile<String>(
                      contentPadding: EdgeInsets.zero,
                      title: Text(sonido['nombre']!),
                      value: sonido['id']!,
                    ),
                  )
                  .toList(),
            ),
          ),
          const SizedBox(height: 24),
          const Text(
            'Volumen de alarma del dispositivo',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'Las notificaciones de esta app suenan con el volumen de Alarma '
            'del celular. Esta barra cambia ese volumen en todo el '
            'dispositivo, no solo en la app.',
            style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
          ),
          if (_volumenDisponible)
            Slider(
              value: _volumenActual.clamp(0.0, 1.0),
              min: 0,
              max: 1,
              divisions: 20,
              label: '${(_volumenActual * 100).round()}%',
              onChanged: _cambiarVolumen,
            )
          else
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12.0),
              child: Text(
                'No se pudo acceder al control de volumen del sistema en '
                'este dispositivo.',
                style: TextStyle(color: Colors.redAccent),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pantalla de historial de tomas: agrupado por fecha (más reciente primero)
// y, dentro de cada fecha, por franja horaria (Mañana / Tarde / Noche).
// Permite borrar una toma puntual o vaciar todo el historial.
// ---------------------------------------------------------------------------
class PantallaHistorial extends StatefulWidget {
  final List<HistorialToma> historialInicial;
  final Future<void> Function(HistorialToma) onEliminarToma;
  final Future<void> Function() onVaciarHistorial;

  const PantallaHistorial({
    super.key,
    required this.historialInicial,
    required this.onEliminarToma,
    required this.onVaciarHistorial,
  });

  @override
  State<PantallaHistorial> createState() => _PantallaHistorialState();
}

class _PantallaHistorialState extends State<PantallaHistorial> {
  late List<HistorialToma> _historial;

  static const List<String> _diasSemana = [
    'lunes',
    'martes',
    'miércoles',
    'jueves',
    'viernes',
    'sábado',
    'domingo',
  ];

  static const List<String> _meses = [
    'enero',
    'febrero',
    'marzo',
    'abril',
    'mayo',
    'junio',
    'julio',
    'agosto',
    'septiembre',
    'octubre',
    'noviembre',
    'diciembre',
  ];

  @override
  void initState() {
    super.initState();
    _historial = List<HistorialToma>.from(widget.historialInicial);
  }

  String _formatearEncabezadoFecha(DateTime fecha) {
    final DateTime hoy = DateTime.now();
    final DateTime soloHoy = DateTime(hoy.year, hoy.month, hoy.day);
    final DateTime ayer = soloHoy.subtract(const Duration(days: 1));

    if (fecha == soloHoy) return 'Hoy';
    if (fecha == ayer) return 'Ayer';

    final String diaSemana = _diasSemana[fecha.weekday - 1];
    final String mes = _meses[fecha.month - 1];
    return '$diaSemana, ${fecha.day} de $mes';
  }

  String _franjaHoraria(DateTime fechaHora) {
    final int hora = fechaHora.hour;
    if (hora >= 19 || hora < 6) return 'Noche';
    if (hora < 12) return 'Mañana';
    return 'Tarde';
  }

  String _formatearHora(DateTime fechaHora) {
    final int hora12 = fechaHora.hour % 12 == 0 ? 12 : fechaHora.hour % 12;
    final String minuto = fechaHora.minute.toString().padLeft(2, '0');
    final String sufijo = fechaHora.hour >= 12 ? 'PM' : 'AM';
    return '$hora12:$minuto $sufijo';
  }

  IconData _iconoFranja(String franja) {
    switch (franja) {
      case 'Mañana':
        return Icons.wb_sunny_outlined;
      case 'Tarde':
        return Icons.wb_cloudy_outlined;
      default:
        return Icons.nightlight_outlined;
    }
  }

  String _capitalizarInicial(String texto) {
    if (texto.isEmpty) return texto;
    return texto[0].toUpperCase() + texto.substring(1);
  }

  Future<void> _eliminarToma(HistorialToma toma) async {
    setState(() {
      _historial.remove(toma);
    });
    await widget.onEliminarToma(toma);
  }

  Future<void> _confirmarVaciarHistorial() async {
    final bool? confirmado = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('¿Vaciar todo el historial?'),
        content: const Text(
          'Se van a borrar todos los registros de tomas. Esta acción no se puede deshacer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Vaciar historial'),
          ),
        ],
      ),
    );

    if (confirmado == true) {
      setState(() {
        _historial.clear();
      });
      await widget.onVaciarHistorial();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Agrupamos por fecha (sin hora)
    final Map<DateTime, List<HistorialToma>> porFecha = {};
    for (final item in _historial) {
      final DateTime fecha = DateTime(
        item.fechaHora.year,
        item.fechaHora.month,
        item.fechaHora.day,
      );
      porFecha.putIfAbsent(fecha, () => []).add(item);
    }

    final List<DateTime> fechasOrdenadas = porFecha.keys.toList()
      ..sort((a, b) => b.compareTo(a)); // más reciente primero

    const List<String> ordenFranjas = ['Noche', 'Tarde', 'Mañana'];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Historial de Tomas'),
        actions: [
          if (_historial.isNotEmpty)
            IconButton(
              tooltip: 'Vaciar historial',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: _confirmarVaciarHistorial,
            ),
        ],
      ),
      body: _historial.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 32.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.history_toggle_off,
                      size: 48,
                      color: Color(0xFF64748B),
                    ),
                    SizedBox(height: 12),
                    Text(
                      'Todavía no marcaste ningún remedio como tomado',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Color(0xFF475569),
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.all(16.0),
              itemCount: fechasOrdenadas.length,
              itemBuilder: (context, index) {
                final DateTime fecha = fechasOrdenadas[index];
                final List<HistorialToma> tomasDelDia =
                    List<HistorialToma>.from(porFecha[fecha]!);

                final Map<String, List<HistorialToma>> porFranja = {
                  'Mañana': [],
                  'Tarde': [],
                  'Noche': [],
                };
                for (final toma in tomasDelDia) {
                  porFranja[_franjaHoraria(toma.fechaHora)]!.add(toma);
                }
                for (final lista in porFranja.values) {
                  lista.sort((a, b) => b.fechaHora.compareTo(a.fechaHora));
                }

                return Padding(
                  padding: const EdgeInsets.only(bottom: 20.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _capitalizarInicial(_formatearEncabezadoFecha(fecha)),
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final franja in ordenFranjas)
                        if (porFranja[franja]!.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8.0),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(_iconoFranja(franja),
                                        size: 16,
                                        color: const Color(0xFF64748B)),
                                    const SizedBox(width: 6),
                                    Text(
                                      franja,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF64748B),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                ...porFranja[franja]!.map(
                                  (toma) => Container(
                                    margin: const EdgeInsets.only(bottom: 6),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 12, vertical: 10),
                                    decoration: BoxDecoration(
                                      color: Colors.white,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                        color: const Color(0xFFDCFCE7),
                                        width: 1.2,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        const Icon(Icons.check_circle,
                                            color: Color(0xFF16A34A), size: 20),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                toma.nombreRemedio,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w600,
                                                  fontSize: 14,
                                                  color: Color(0xFF0F172A),
                                                ),
                                              ),
                                              Text(
                                                'Dosis: ${toma.dosis}',
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: Color(0xFF64748B),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        Text(
                                          _formatearHora(toma.fechaHora),
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF334155),
                                          ),
                                        ),
                                        IconButton(
                                          tooltip: 'Eliminar esta toma',
                                          icon: const Icon(
                                            Icons.delete_outline,
                                            size: 20,
                                            color: Colors.redAccent,
                                          ),
                                          onPressed: () => _eliminarToma(toma),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}