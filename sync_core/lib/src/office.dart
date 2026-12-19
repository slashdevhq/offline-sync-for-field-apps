import 'models.dart';

/// The server, seen from the phone. Methods answer, they don't throw.
abstract interface class Office {
  Future<(Answer, List<Job>?)> jobs(Session session);

  /// Sends a note or a status change.
  Future<Answer> send(Session session, Change change);

  /// Asks how much of a photo the office already has.
  Future<Answer> startPhoto(Session session, Change change);

  Future<Answer> sendPhotoPart(
    Session session,
    Change change,
    int from,
    List<int> bytes,
  );
}

/// Everything that can come back. The engine has to handle each one.
sealed class Answer {}

/// The office has it. For a status change, [version] is the job's new version.
class Saved extends Answer {
  Saved([this.version]);
  final int? version;
}

/// The office has this many bytes of the photo.
class PartWay extends Answer {
  PartWay(this.received);
  final int received;
}

/// Someone else changed the status first. A person has to choose.
class Conflict extends Answer {
  Conflict(this.office);
  final OfficeStatus office;
}

/// The office will never accept this as it is. Trying again won't help.
class Refused extends Answer {
  Refused(this.why);
  final String why;
}

/// The login has run out. The work is fine, the person has to log in.
class LoginExpired extends Answer {}

/// It may work later. With [stopAll] there's no point in trying the rest now:
/// there is no connection, or the office asked for a pause of [pause].
class TryLater extends Answer {
  TryLater(this.why, {this.stopAll = false, this.pause});
  final String why;
  final bool stopAll;
  final Duration? pause;
}
