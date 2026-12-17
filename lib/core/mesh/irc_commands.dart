/// Result of parsing an IRC-style slash command in the chat input bar.
sealed class IrcCommand {
  const IrcCommand();
}

class JoinChannelCommand extends IrcCommand {
  const JoinChannelCommand(this.channel);
  final String channel;
}

class LeaveChannelCommand extends IrcCommand {
  const LeaveChannelCommand(this.channel);
  final String? channel;
}

class DirectMessageCommand extends IrcCommand {
  const DirectMessageCommand({required this.target, required this.text});
  final String target;
  final String text;
}

class NickCommand extends IrcCommand {
  const NickCommand(this.nickname);
  final String nickname;
}

class WhoCommand extends IrcCommand {
  const WhoCommand();
}

class GeoCommand extends IrcCommand {
  const GeoCommand({this.geohash, this.latitude, this.longitude});
  final String? geohash;
  final double? latitude;
  final double? longitude;
}

class ModeCommand extends IrcCommand {
  const ModeCommand(this.modeName);
  final String modeName;
}

class ClearCommand extends IrcCommand {
  const ClearCommand();
}

class WipeCommand extends IrcCommand {
  const WipeCommand();
}

class PerfCommand extends IrcCommand {
  const PerfCommand();
}

class PowCommand extends IrcCommand {
  const PowCommand(this.difficulty);
  final int difficulty;
}

class PayCommand extends IrcCommand {
  const PayCommand({this.rawToken, this.amountSats, this.memo});
  final String? rawToken;
  final int? amountSats;
  final String? memo;
}

class HelpCommand extends IrcCommand {
  const HelpCommand();
}

class InvalidIrcCommand extends IrcCommand {
  const InvalidIrcCommand(this.error);
  final String error;
}

class SendPlainTextCommand extends IrcCommand {
  const SendPlainTextCommand(this.text);
  final String text;
}

abstract final class IrcCommandParser {
  static const String helpText = '''
IRC Commands:
  /join #room          Join or switch to a mesh channel (e.g. #mesh, #dev)
  /leave               Leave current channel and return to #mesh
  /msg <nick|id> <txt> Send E2EE Noise/Nostr direct message
  /who                 List nearby BLE mesh & known peers
  /nick <name>         Change your local display nickname
  /geo <hash|lat,lon>  Join a Nostr Geohash room (e.g. /geo tdr1y or /geo 28.61,77.20)
  /pow <0..16>         Set NIP-13 Proof-of-Work difficulty for Geohash rooms
  /pay <sats|token>    Send or claim Cashu eCash tokens (cashuA / cashuB)
  /mode <everyday|stealth> Switch between encrypted vault or RAM-only stealth
  /clear               Clear current room transcript
  /perf                Show display Hz, supported modes, and frame timings
  /wipe                Trigger immediate Panic Wipe (keys + history)
  /help                Show this command reference''';

  static IrcCommand parse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      return const InvalidIrcCommand('Empty input');
    }
    if (!trimmed.startsWith('/')) {
      return SendPlainTextCommand(trimmed);
    }

    final spaceIdx = trimmed.indexOf(' ');
    final cmd = (spaceIdx == -1 ? trimmed : trimmed.substring(0, spaceIdx))
        .toLowerCase();
    final rest = spaceIdx == -1 ? '' : trimmed.substring(spaceIdx + 1).trim();

    switch (cmd) {
      case '/join':
      case '/j':
        if (rest.isEmpty) {
          return const InvalidIrcCommand('Usage: /join #channel');
        }
        final name = rest.startsWith('#') ? rest.toLowerCase() : '#${rest.toLowerCase()}';
        return JoinChannelCommand(name);
      case '/leave':
      case '/part':
        return LeaveChannelCommand(rest.isEmpty ? null : rest.toLowerCase());
      case '/msg':
      case '/dm':
      case '/m':
        final firstSpace = rest.indexOf(' ');
        if (rest.isEmpty || firstSpace == -1) {
          return const InvalidIrcCommand('Usage: /msg <nick|shortId> <message>');
        }
        final target = rest.substring(0, firstSpace).trim();
        final text = rest.substring(firstSpace + 1).trim();
        if (target.isEmpty || text.isEmpty) {
          return const InvalidIrcCommand('Usage: /msg <nick|shortId> <message>');
        }
        return DirectMessageCommand(target: target, text: text);
      case '/who':
      case '/peers':
        return const WhoCommand();
      case '/nick':
        if (rest.isEmpty || rest.length > 32) {
          return const InvalidIrcCommand('Usage: /nick <1..32 chars>');
        }
        return NickCommand(rest);
      case '/geo':
        if (rest.isEmpty) {
          return const InvalidIrcCommand(
            'Usage: /geo <geohash> or /geo <lat>,<lon>',
          );
        }
        if (rest.contains(',')) {
          final parts = rest.split(',');
          if (parts.length == 2) {
            final lat = double.tryParse(parts[0].trim());
            final lon = double.tryParse(parts[1].trim());
            if (lat != null &&
                lon != null &&
                lat >= -90 &&
                lat <= 90 &&
                lon >= -180 &&
                lon <= 180) {
              return GeoCommand(latitude: lat, longitude: lon);
            }
          }
          return const InvalidIrcCommand('Invalid coordinates. Use /geo 28.6139,77.2090');
        }
        return GeoCommand(geohash: rest.toLowerCase());
      case '/mode':
        final m = rest.toLowerCase();
        if (m != 'everyday' && m != 'stealth') {
          return const InvalidIrcCommand('Usage: /mode <everyday|stealth>');
        }
        return ModeCommand(m);
      case '/clear':
        return const ClearCommand();
      case '/wipe':
      case '/panic':
        return const WipeCommand();
      case '/perf':
      case '/fps':
        return const PerfCommand();
      case '/pow':
        final diff = int.tryParse(rest);
        if (diff == null || diff < 0 || diff > 16) {
          return const InvalidIrcCommand('Usage: /pow <0..16>');
        }
        return PowCommand(diff);
      case '/pay':
      case '/cashu':
        if (rest.isEmpty) {
          return const InvalidIrcCommand('Usage: /pay <sats> [memo] or /pay <cashuA|cashuB token>');
        }
        if (rest.startsWith('cashuA') || rest.startsWith('cashuB')) {
          final sp = rest.indexOf(' ');
          final tok = sp == -1 ? rest : rest.substring(0, sp);
          return PayCommand(rawToken: tok);
        }
        final parts = rest.split(RegExp(r'\s+'));
        final sats = int.tryParse(parts.first);
        if (sats == null || sats <= 0) {
          return const InvalidIrcCommand('Usage: /pay <sats> [memo] or /pay <cashuA|cashuB token>');
        }
        final memo = parts.length > 1 ? rest.substring(parts.first.length).trim() : null;
        return PayCommand(amountSats: sats, memo: memo);
      case '/help':
      case '/?':
        return const HelpCommand();
      default:
        return InvalidIrcCommand('Unknown command: $cmd (try /help)');
    }
  }
}
