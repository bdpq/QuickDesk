/// A requested role is not a grant. Discard old acknowledgements on switches.
enum SessionRole { control, view, file, preview }

class SessionAccess {
  SessionAccess(this.requested, {this.locked = false});
  final bool locked;
  SessionRole requested;
  SessionRole? granted;
  bool denied = false;
  bool? negotiated;
  bool get input => granted == SessionRole.control;
  bool get files => input || granted == SessionRole.file;
  String get capabilities => 'qd-session-role qd-role-${requested.name}';

  void hostCapabilities(String caps) {
    negotiated = caps.split(' ').contains('qd-session-role');
    if (negotiated == false) {
      // A legacy peer cannot enforce a restricted invitation.
      denied = locked;
      granted = locked ? null : requested;
    }
  }

  bool request(SessionRole role) {
    if (locked || requested == SessionRole.file || negotiated == null || role == requested) return false;
    requested = role;
    granted = negotiated! ? null : requested;
    denied = false;
    return true;
  }

  void acknowledge(String role) {
    if (negotiated == false) return;
    if (role == 'denied') {
      denied = true;
      granted = null;
    } else if (requested.name == role) {
      granted = requested;
      denied = false;
    }
  }
}

/// Android hosts expose screen sharing, input, and file transfer/file browser.
/// Keep the negotiated role per peer; restricted grants still cap what a peer
/// may request.
class HostRole {
  HostRole({this.ceiling, this.fileAllowed});

  final SessionRole? ceiling;

  /// File role also requires Android's shared-storage permission; the host
  /// controller supplies the cached permission state.
  final bool Function()? fileAllowed;
  bool _configured = false;
  bool _negotiated = false;
  bool input = false;
  bool files = false;
  String _role = '';

  String get role => _role;

  String? configure(String caps) {
    if (_configured) return null;
    _configured = true;
    final tokens = caps.split(' ');
    _negotiated = tokens.contains('qd-session-role');
    if (!_negotiated) {
      input = ceiling == null;
      files = input;
      _role = input ? 'control' : '';
      return input ? null : 'denied';
    }
    final roles = tokens.where((token) => token.startsWith('qd-role-'));
    return change(roles.length == 1 ? roles.single.substring(8) : '');
  }

  String change(String role) {
    if (!_negotiated) {
      input = false;
      files = false;
      _role = '';
      return 'denied';
    }
    if (role == 'control' &&
        (ceiling == null || ceiling == SessionRole.control)) {
      input = true;
      files = true;
      _role = role;
      return role;
    }
    if (role == 'file' &&
        (ceiling == null ||
            ceiling == SessionRole.control ||
            ceiling == SessionRole.file) &&
        (fileAllowed?.call() ?? true)) {
      input = false;
      files = true;
      _role = role;
      return role;
    }
    if (role == 'view' &&
        (ceiling == null ||
            ceiling == SessionRole.control ||
            ceiling == SessionRole.view)) {
      input = false;
      files = false;
      _role = role;
      return role;
    }
    if (role == 'preview') {
      input = false;
      files = false;
      _role = role;
      return role;
    }
    input = false;
    files = false;
    _role = '';
    return 'denied';
  }
}
