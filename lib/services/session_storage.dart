import 'package:hooplab/models/session.dart';
import 'package:hooplab/services/json_list_file.dart';

class SessionStorage {
  static final _store = JsonListFile<Session>(
    'sessions.json',
    fromJson: Session.fromJson,
    toJson: (s) => s.toJson(),
  );

  static Future<List<Session>> loadAll() => _store.read();

  static Future<void> save(Session session) async {
    final sessions = await loadAll();
    final idx = sessions.indexWhere((s) => s.id == session.id);
    if (idx >= 0) {
      sessions[idx] = session;
    } else {
      sessions.insert(0, session);
    }
    await _store.write(sessions);
  }

  static Future<void> delete(String sessionId) async {
    final sessions = await loadAll();
    sessions.removeWhere((s) => s.id == sessionId);
    await _store.write(sessions);
  }
}
