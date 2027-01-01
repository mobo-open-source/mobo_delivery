/// The session ids Odoo has replaced during this run, and what with.
///
/// Odoo 19 and later renew a session's id every few hours and delete the old
/// one two minutes later. A screen that read the session before a renewal
/// still holds the old id. Whatever it saves afterwards goes through [latest],
/// so the old id can't come back.
class RenewedSessionIds {
  RenewedSessionIds._();

  static final Map<String, String> _renewed = {};

  /// Notes that Odoo replaced [previousId] with [id].
  static void add(String previousId, String id) => _renewed[previousId] = id;

  /// The id in use now for the session that once had [id].
  static String latest(String id) {
    var current = id;
    // Bounded, so ids that point at each other can't loop forever.
    for (var i = 0; i < _renewed.length; i++) {
      final next = _renewed[current];
      if (next == null) break;
      current = next;
    }
    return current;
  }
}
