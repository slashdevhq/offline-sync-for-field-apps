<a href="https://slashdev.io/software-services/mobile-app-development"><img src="assets/banner.jpg" alt="No signal, no lost work: how a field service app saves on the phone first and sends later, with working code and tests for the ways work usually gets lost. By Slashdev" width="100%"></a>

# Offline-first field service app: how to sync without losing work

**An offline app keeps work safe by saving every change on the phone first, giving it an ID that never changes, and sending it again until the server confirms it. When two people change the same job, it keeps both versions and asks a person.** The hard part isn't working without signal. It's what happens when the signal comes back.

This repo has that hard part as working code, in Dart, the language Flutter apps are written in. It's for people planning an app for technicians, inspectors or delivery crews, and for the developers who build it.

| What's here | What it is |
|---|---|
| [`sync_core/`](sync_core) | The saved queue: notes, status changes and photos. No packages needed |
| [`server/`](server) | A pretend office server that can be slow, lose replies, fail or log you out |
| [`demo.dart`](demo.dart) | A day with bad signal, in a few seconds |
| [`tests/`](tests) | 35 tests, most of them about ways work gets lost |

**There are no app screens in this repo yet,** and nothing here has run on a phone. You get the part under the screens, tested on a computer.

**Last checked: December 19, 2026.**

**On this page:** [Try it](#try-it) · [How it works](#how-it-works) · [What goes wrong](#what-goes-wrong-and-what-the-app-does) · [Two people, one job](#when-two-people-change-the-same-job) · [Test results](#test-results) · [Use it in an app](#use-it-in-a-flutter-app) · [Your server](#what-your-server-has-to-do) · [Before you build](#questions-to-settle-before-building) · [When to skip it](#when-you-dont-need-offline) · [Limits](#what-this-code-doesnt-do) · [Questions](#common-questions)

---

## Try it

You need Dart 3, which comes with [Flutter](https://docs.flutter.dev/install). There's nothing else to install, and nothing leaves your computer.

```bash
git clone https://github.com/slashdevhq/offline-first-field-service-app.git
cd offline-first-field-service-app
dart demo.dart
```

Dana's day is made up. She works in a basement without signal, her phone dies, and the office cancels the job while she's finishing it. Part of what it prints:

```text
Dana logs in. Two replies get lost on the way back
   DEMO-1  status "on site"   Needs your attention: office changed this job to "cancelled" before yours arrived
   DEMO-1  note               Sent
   DEMO-1  photo              Sent
   DEMO-1  status "done"      Saved on this phone
   DEMO-4  note               Needs your attention: The office has closed this job
```

Nothing was lost, nothing was saved twice, and the two things a computer shouldn't decide are waiting for Dana. The [full output](results/demo.txt) is here.

---

## How it works

<img src="assets/how-it-works.jpg" alt="Four steps. Save: written on the phone first, with its own ID. Send: when there is signal, again if needed. Check: the server ignores an ID it already has. Confirm: only then does the screen say Sent" width="100%">

1. **Save first.** When Dana taps Save, the change is written to a file on the phone. The screen says "Saved on this phone" only after that. If the phone is full, it says the note was *not* saved.
2. **Give it an ID once.** Every retry uses the same ID. If the server already has that ID, it repeats its first answer and doesn't add anything.
3. **Send until confirmed.** If it fails, the app waits 2 seconds, then 4, then 8, up to 5 minutes. Each wait is shortened by a random amount, so a whole crew coming out of a tunnel doesn't hit the server at once.
4. **Believe only a real answer.** "Sent" needs a reply from the server that repeats the change's ID. A hotel Wi-Fi login page doesn't count.
5. **Ask a person when it matters.** Conflicts and refused changes go to a "Needs your attention" list. They stay there until someone decides.

**The order things are sent in:** status changes on one job go strictly in order. Notes go oldest first, but one that keeps failing doesn't hold up the others. Photos go last because they're big. Every change carries a number, so the server can always tell the real order.

**What the screen should say:**

| Words | Meaning |
|---|---|
| **Saved on this phone** | It's safe here, and the office doesn't have it yet |
| **Sent** | The office has confirmed it |
| **Needs your attention** | Trying again won't help. A person has to choose |
| **You let this go** | The person chose the office's version. It stays in the list |

---

## What goes wrong, and what the app does

| What goes wrong | What a simple app does | What this one does |
|---|---|---|
| **The reply gets lost after the server saved** | Sends it again, and now there are two | Sends it again with the same ID. The server ignores the repeat |
| **The app is killed halfway through saving** | The file is damaged, sometimes all of it | Each line has a checksum. Only the unfinished line is dropped, and the screen never said it was saved |
| **Two people change one job** | The last one wins, and nobody is told | Keeps the office's version and asks the person |
| **The phone's clock is wrong** | Old changes overwrite new ones, or retries stop | Never uses the phone's clock to decide anything |
| **The login expires while offline** | Deletes the queue on logout | Keeps everything and asks for a login |
| **A different person logs in** | Sends the first person's work under the second name | Holds it until the first person logs in again |
| **A photo stops halfway** | Starts again from zero, every time | Asks the server how much arrived and carries on from there |
| **The server will never accept a change** | Tries forever, or drops it silently | Shows why, keeps the text, and lets the person fix it |
| **One bad change is stuck** | Everything behind it waits too | The rest goes ahead, except later status changes on the same job |
| **Wi-Fi shows a login page** | Sees "200 OK" and marks it sent | Doesn't recognise the answer, so it tries again |
| **The phone is full** | Looks saved, but isn't | Says it's not saved, and earlier work stays readable |

---

## When two people change the same job

<img src="assets/two-people.jpg" alt="Dana marks the job done while offline. The office cancels it at the same time. The app keeps both versions and Dana chooses: use mine, or use theirs" width="100%">

**Decide this per kind of information, not once for the whole app.** These are the rules in this repo:

| Kind | Rule | Why |
|---|---|---|
| **Notes** | Keep all of them | Two notes don't contradict each other |
| **Photos** | Keep all of them | Same |
| **Status, both chose the same** | Nothing to decide | They agree |
| **Status, different** | The office's version stays until the person chooses | "Cancelled" and "done" can't both be true, and somebody may be about to send an invoice |

To spot a conflict, each job has a version number that goes up when its status changes. The phone sends the version Dana was looking at. If the office has a newer one, someone got there first.

**Why not "last write wins"?** Android's guide calls it [a common approach for mobile apps](https://developer.android.com/topic/architecture/data-layer/offline-first), and it's fine for things like settings. It compares times that the devices attach to their changes. So a phone with the wrong clock can win when it shouldn't, and the person who loses isn't told.

---

## Test results

**All 35 tests passed on December 19, 2026.** The [full list](results/tests.txt) is in the repo. Run them yourself in under a minute:

```bash
dart tests/all.dart
```

| Failure | How it was tested |
|---|---|
| **Reply lost** | The server saves, then hangs up without answering, up to three times in a row |
| **Killed mid-write** | The file is cut at every possible byte, then opened and used again |
| **Killed for real** | A separate program saves and sends notes, and gets killed 25 times at random moments. Every note it had confirmed arrived exactly once |
| **Two people, one job** | Six tests: use mine, use theirs, they changed it again, both chose the same, and later changes made before or after the question came up |
| **Wrong clock** | The clock jumps from 2031 to 1999 while a change waits to be sent again |
| **Login expired** | Work goes on while logged out, the app restarts, then the person logs in |
| **Photo stopped halfway** | The connection drops, the app restarts, and no part is sent twice |
| **Refused for good** | The note is too long, or the job is closed |

**We also broke the code on purpose, in 20 ways,** for example by making the server forget IDs. The first time, the tests missed 5 of the 20. We improved the tests, and now they notice all of them. That script isn't in the repo.

**Writing the tests found two real mistakes in our first version.** After a "phone full" error, the next note was saved in a way that couldn't be read back. And one note blocked by a firewall held up everything behind it. Both are fixed and have a test.

---

## Use it in a Flutter app

**`sync_core` is plain Dart, so a Flutter app can use it by folder path. We haven't tried that yet.** You'd add four things:

1. **Screens:** a job list, a job page, and the "Needs your attention" list.
2. **A better place to save.** Swap the text file for SQLite, a small database made for phones. It's built so that [a change happens completely or not at all](https://www.sqlite.org/atomiccommit.html), even after a power cut. What it has to do is in [`store.dart`](sync_core/lib/src/store.dart), about 30 lines.
3. **The login token** in the phone's secure storage, never in the queue file.
4. **Moments to sync:** when the app opens, after each change, when the signal returns, and when a retry is due.

```dart
final note = await app.addNote('DEMO-1', 'Replaced the valve');
// Only now may the screen say "Saved on this phone".
await app.sync(); // can throw NotSaved too, if the phone is full
final wait = app.nextTryIn; // null: nothing to do, or a person is needed
if (wait != null) Timer(wait, app.sync);
```

### Don't promise "it syncs in the background"

**Phones decide when a closed app may run, so treat background sync as a bonus.**

- **iPhone:** for background refresh, Apple says [the system decides the best time and gives the app up to 30 seconds](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app). For uploads that take longer, it points to a separate tool, URLSession.
- **Android:** the system can [end an app it no longer needs at any time](https://developer.android.com/guide/components/activities/process-lifecycle) to free memory. Google's [WorkManager](https://developer.android.com/develop/background-work/background-tasks/persistent) is made for work that must survive that, and a restart.

So show a count of unsent work where the crew can see it, and teach one habit: open the app before you drive home.

Flutter's own guide to [offline-first apps](https://docs.flutter.dev/app-architecture/design-patterns/offline-first) is a good next read.

---

## What your server has to do

**Half of "no lost work" is on the server.** An app can't prevent duplicates alone.

- **Remember every change ID, and the answer it gave.** Save both in the same database transaction as the change itself, with a rule that an ID can only exist once.
- **Check that a repeated ID is the same change from the same person.** Otherwise refuse it.
- **Answer differently for "try later", "log in again", "someone changed this" and "never".** One general error for everything leaves the app guessing.
- **Keep a version number per job,** and compare it when a status arrives.
- **Use its own clock** for the official time. Store the phone's time next to it, as information.
- **Check that the person is on that job,** for every change. The app's own checks don't protect you.
- **Say how much of a photo it has,** so an upload can carry on.

### Make trouble yourself

Start the pretend server with `dart server/mock_server.dart`, then switch trouble on from another window:

```bash
curl -d '{"dropReply": 2}' http://localhost:8090/trouble
curl -d '{"expireLogins": true}' http://localhost:8090/trouble
curl -d '{"someoneChanges": {"job": "DEMO-1", "status": "cancelled"}}' http://localhost:8090/trouble
```

There's also `slowMs`, `errors` and `wifiPage`. It only answers your own computer, has no passwords, and forgets everything when it stops.

---

## Questions to settle before building

Ask these before anyone writes code. They change the price more than the number of screens does.

- [ ] What must work without signal, and what may wait? A list helps: see jobs, add notes, take photos, get a signature, take payment
- [ ] How long can someone be offline: an hour, a shift, a week?
- [ ] How many jobs and photos have to fit on the phone?
- [ ] Who may change the same job at the same time, and who wins for each field?
- [ ] Who looks at "Needs your attention", and how fast?
- [ ] What happens if a job is cancelled or given to someone else while the phone is offline?
- [ ] Do people share phones? Whose unsent work may the next person see?
- [ ] What if a phone is lost with unsent work on it, or someone leaves the company?
- [ ] Can photos shrink before sending? Do you need the location and time inside them?
- [ ] Which system has the final say: the app, your CRM or your accounting software?
- [ ] How will someone in the office notice a phone that hasn't sent anything for two days?

**If the app shows patients, or homes and alarm codes,** also decide what may be stored on a phone at all, and how it's locked and wiped.

---

## When you don't need offline

**Skip it if your crew nearly always has signal and a failed save only costs a minute.** Offline work adds conflicts, a queue and many more tests.

| Your situation | Start with |
|---|---|
| Office staff on Wi-Fi | A normal web app |
| Crews with a weak spot now and then | A normal app that keeps the form filled in and offers "Try again" |
| People only need to read things on site | Download today's jobs. Reading offline is far simpler than writing |
| Basements, rural roads, plant rooms, ships | Offline-first, like here |
| Payments or live stock levels | Online for that step. Two people can't both sell the last part |

Also look at ready-made field service products first. If one fits how you work, it will be quicker than building.

---

## What this code doesn't do

- **No screens, camera or background sync.** Nothing has run on a phone, so we don't know how it behaves on one.
- **A power cut is a smaller promise than a killed app.** Apple warns that a normal file save [may not survive a power loss or system crash](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/fsync.2.html), because the disk can still be holding it. We tested killed apps, not power cuts.
- **It can't save what's only on the screen.** Words typed but not saved are lost if the app dies. Save drafts as people type.
- **A lost or wiped phone loses its unsent work.** So does deleting the app.
- **Nothing is encrypted.** Notes, addresses and photos are readable in the app's folder.
- **The file only grows,** and sent photos stay on the phone. A real app needs to clean up work that's been confirmed.
- **Two taps make two notes.** The ID stops repeats by the app, not by the thumb. Turn the button off while it saves.
- **A change that keeps failing without a clear "no" is tried forever,** at most every five minutes. The app can show how often it has tried, but nobody is warned.
- **Whole photos are held in memory.** Fine for photos, not for video.
- **Checksums find accidents, not tampering.**
- **If a line is damaged later, that change can be lost.** The app counts it and keeps the bytes in `damaged.txt`. Show that count to someone.
- **It's a teaching example.** Have an engineer review and adapt it before a crew depends on it.

### Packages

**None.** Everything uses Dart's own libraries, and the tests have their own tiny runner. An app built on this would need a few, at least for SQLite, the camera and secure storage.

---

## Common questions

**How does an offline app sync without losing data?**
It writes each change to the phone before anything else, sends it with an ID that never changes, and keeps it until the server confirms that ID. The server ignores IDs it already has. Conflicts go to a person.

**Who can build a field service app that works offline?**
A software company or developer with mobile and server experience, because the safety depends on both sides. Ask to see a test where the reply is lost and one where two people change the same job. Slashdev builds apps like this too.

**Can Flutter apps work offline?**
Yes. Flutter apps can save files and databases on the phone like any other app. Flutter doesn't sync them for you, so you build that or use a product for it.

**How do I stop duplicate records when an app retries?**
Create the ID on the phone when the person taps Save, and have the server keep a list of IDs it has handled. Creating the ID at sending time doesn't work, because every retry gets a new one.

**What if two technicians update the same job offline?**
Keep both notes and both sets of photos. For a status, let the first one stand and ask the second person what they want to do.

**Will it sync while the phone is in someone's pocket?**
Sometimes. Both iPhone and Android limit what a closed app may do, so the crew should be able to see what hasn't been sent.

**Can we add offline later?**
Yes, but it's harder than starting with it. If you may need it, have the phone create the IDs from day one and keep a version number on each job. Both are cheap early on.

**Should we use a ready-made sync product?**
Often, yes. They save a lot of work. Check how it handles each row in [the table above](#what-goes-wrong-and-what-the-app-does), who decides in a conflict, and what happens to your data if you leave. We haven't compared any here.

---

## How we tested this

- We ran everything on December 19, 2026, on one Mac, with Dart 3.14.0. The demo and tests also passed on Dart 3.0.1. We didn't try Windows, Linux, iPhone or Android.
- The phone and the server in the tests both run on the same computer, over a real local connection. Real mobile networks fail in more ways than this.
- "Phone full" was imitated in code. We didn't fill a disk.
- We wrote both the code and the tests. Passing them shows these cases work, not that every case does.
- The `Timer` example above was checked by Dart's analyzer, but not run.
- The people, jobs and addresses are made up. None of this comes from client work.

**Found a way to lose a note?** [Tell us](CONTRIBUTING.md). That's the most useful report we can get.

---

## Who makes this

**[Slashdev](https://slashdev.io) is an AI-first software development company.** We design and build iPhone and Android apps, and the servers behind them. One example is the [Flutter app for AIME Health](https://slashdev.io/our-portfolio/aime-health), a mental health company in the UK.

Planning an app for people who work without signal? Bring your answers to [the questions above](#questions-to-settle-before-building) and **[talk to us](https://slashdev.io/contact)**.

---

## License

This guide is under [CC BY 4.0](LICENSE): use it anywhere, with credit and a link to Slashdev. The code in `sync_core/`, `server/`, `tests/` and `demo.dart` is under the [MIT License](LICENSE-CODE).
