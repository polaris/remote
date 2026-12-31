"""Generates .tours/remote.tour, the VS Code CodeTour version of docs/tour/tour.typ.

Each step is anchored by a pattern (an escaped piece of text on its line), so that it follows
the code when lines move. The line number is included as well, and checked against the
pattern here: an anchor that does not exist, or does not point at the first match, stops the
script.

Run from anywhere after changing the steps below:
    python3 docs/tour/codetour.py
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2]

SPECIAL = set("\\^$.|?*+()[]{}/")


def escape(text):
    return "".join("\\" + c if c in SPECIAL else c for c in text)


def line_of(path, anchor):
    lines = (ROOT / path).read_text().split("\n")
    for i, line in enumerate(lines):
        if anchor in line:
            return i + 1
    raise SystemExit(f"anchor not found in {path}: {anchor}")


def step(path, anchor, title, description):
    line = line_of(path, anchor)
    pattern = escape(anchor)
    # The pattern must find the same line in the file as a whole, as CodeTour searches it.
    text = (ROOT / path).read_text()
    match = re.search(pattern, text)
    assert match and text[: match.start()].count("\n") + 1 == line, (path, anchor)
    return {"file": path, "line": line, "pattern": pattern, "title": title, "description": description.strip()}


def text_step(title, description):
    return {"title": title, "description": description.strip()}


def run(test):
    # Catch2 reads a comma as "or" between test names; a backslash makes it part of the name.
    return '>> ./build/Debug/tests/remote_tests "' + test.replace(",", "\\,") + '"'


steps = [
    text_step("Willkommen", """
# remote: Geführte Tour durch den Code

Diese Tour folgt einem Aufruf `add(1, 2)` von der Deklaration bis zum Ergebnis, in **41 Stationen** und sechs Etappen:

1. **Die Oberfläche** (Station 1–5): Vertrag, `procedure`, `invocation`, Server, `async_call`
2. **Hinaus auf die Leitung** (6–13): Nachrichten, `call_op`, die Schritte auf dem Strand, `start_call`, sammelndes Schreiben
3. **Auf der anderen Seite** (14–23): Annehmen, Lesen, Prüfen, `dispatch`, Typlöschung, Handler
4. **Der Rückweg** (24–27): Antwort packen, zuordnen, aufwachen, Ergebnis
5. **Die Ränder** (28–34): Abbruch, Gegendruck, Wiederholen, Wiederverbinden, Schließen, Stoppen, Fehlercodes
6. **Erweiterungen** (35–41): Kontext und Peer, Streams, Introspektion, `any_stream` und Pipe, Tests, Fuzzer

Jede Station sagt, **worauf du achten** sollst, und endet mit einer **Frage**. Die Antwort steht jeweils am Anfang der nächsten Station. Stationen mit mehreren Stellen im Code haben Unterschritte (2b, 2c …). Achte überall darauf, wo der Code läuft: auf dem Thread des Aufrufers, auf dem Strand der Verbindung oder auf dem Executor des Completion Handlers.

Dieselbe Tour gibt es als PDF mit Code-Auszügen und Routenbild (`docs/tour/tour.typ`). Ausführlich, mit Begründungen und Diagrammen, steht alles im Systemhandbuch (`docs/handbuch/handbuch.typ`). E- und F-Nummern verweisen auf die Tabellen der Entscheidungen und Funde in seinem Kapitel 16. Beide Dokumente baust du so:

>> typst compile --root . docs/tour/tour.typ && typst compile --root . docs/handbuch/handbuch.typ

Für die Vorschläge zum Ausprobieren brauchst du einen Debug-Build mit Tests (`build/Debug`, siehe README).
"""),

    # ---------------------------------------------------------------- Etappe I
    step("examples/kv_store/kv_api.h", "namespace kv {", "1 · Der Vertrag", """
**Etappe I: Die Oberfläche.** Was ein Nutzer von `remote` sieht: eine Deklaration, eine Registrierung, ein Aufruf. Alles Weitere in der Tour ist die Antwort auf die Frage, wie diese drei Zeilen funktionieren.

Das Beispiel `kv_store` ist ein Schlüssel-Wert-Speicher. Diese Datei ist seine ganze Schnittstelle. Server und Client binden sie beide ein, und mehr verbindet die beiden Programme nicht.

**Worauf achten**
- Eine Prozedur ist **Name plus Signatur**, dazu optional die Eigenschaft `remote::idempotent`. Der Name geht über die Leitung, die Signatur prüft der Compiler auf beiden Seiten.
- Es gibt keine IDL und keinen Codegenerator. Die Header-Datei ist die IDL. Wer Prozeduren bündeln will, schreibt `remote::service<kv::put, kv::get, …>` (`class service` in `include/remote/procedure.h`). Zwei Prozeduren mit demselben Namen kompilieren dann nicht.
- `inline constexpr` macht aus jeder Prozedur ein Objekt, das in allen Übersetzungseinheiten dasselbe ist (C++17), ohne Verstoß gegen die One-Definition-Rule.
- `remote::idempotent` ist eine Zusage an den Aufrufer: Zweimal ausgeführt wirkt die Prozedur wie einmal. Nur dann darf ein Client einen Aufruf erneut senden, wenn offen ist, ob er schon lief (Station 30). Den Server kümmert die Markierung nicht.

**Frage:** Warum ist `kv.erase` nicht als idempotent markiert, obwohl zweimaliges Löschen denselben Zustand hinterlässt wie einmaliges?

*Im Handbuch: Kapitel 1 „Überblick“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 14 „C++-Techniken“: „`inline constexpr`“, „Eigenschaften als Typen: `remote::idempotent`“, „Namen zur Übersetzungszeit prüfen: `service`“. Kapitel 16 „Entscheidungen und Funde“: E1, E29.*
"""),
    step("include/remote/procedure.h", "class procedure<Name, Result(Args...), Properties...> {", "2 · procedure: Name, Signatur und Eigenschaft im Typ", """
*Antwort zu 1:* Weil die Antwort nicht dieselbe ist. Der erste Lauf meldet `true`, ein zweiter `false`, „nichts zu löschen“. Hat der erste Versuch gelöscht und kam nur seine Antwort zu spät, bekäme der Aufrufer nach dem erneuten Senden `false` und hielte den Schlüssel für nie vorhanden. Idempotent heißt hier: Ein zweiter Lauf ändert weder die Wirkung noch das, was der Aufrufer erfährt. Der Kommentar über dem Namensraum sagt genau das.

---

**Worauf achten**
- Der Name ist ein **Template-Argument** vom Typ `fixed_string` (nächster Schritt). Weil der Name zum Typ gehört, zeigt `name()` auf ein statisches Objekt und kann nicht baumeln.
- Die partielle Spezialisierung zerlegt den Funktionstyp in `Result` und `Args...`, dahinter folgen die Eigenschaften. Die `static_assert`s prüfen mit Concepts, dass Ergebnis und Argumente serialisierbar sind und die einzige Eigenschaft `idempotent` ist.
- `operator()` **serialisiert sofort**: `pack_array` mit `sizeof...(Args)` Elementen, dann ein Faltausdruck über alle Argumente. Danach braucht niemand mehr die Argumente, auch nicht, wenn sie Referenzen auf Temporäre waren.
- Die gelöschte Überladung fängt Argumente ab, die verengt würden, etwa `add(1.5, 2)`. Für sie passt das Template mit `Ts &&...` besser als `const Args &...`, das umwandeln müsste, und der Aufruf einer gelöschten Funktion kompiliert nicht.
"""),
    step("include/remote/procedure.h", "struct fixed_string {", "2b · fixed_string: der Name als Template-Argument", """
`fixed_string` ist eine Klasse, die als Template-Parameter taugt (C++20): Ihr Konstruktor ist `consteval` und implizit, also wird ein String-Literal wie `"kv.get"` direkt zum Argument, und ihr Member ist öffentlich, wie es die Sprache für solche Klassen verlangt.
"""),
    step("include/remote/procedure.h", "concept narrowing", "2c · Verengung erkennen", """
Ob eine Umwandlung verengt, entscheidet dieses Concept mit einem Trick: Listen-Initialisierung verbietet Verengung, und ein `requires`-Ausdruck macht aus „kompiliert nicht“ ein `false`. Geprüft wird das zur Übersetzungszeit, in den Tests selbst (`tests/test_procedure.cpp`).

**Ausprobieren:** Schreibe in einen Test in `tests/test_procedure.cpp` die Zeile `auto inv = add(1.5, 2);`. Der Compiler meldet den Aufruf einer gelöschten Funktion. Mit `add(1, 2)` kompiliert es.

**Frage:** Warum serialisiert `operator()` die Argumente sofort, statt sie zu speichern und erst beim Senden zu packen?

*Im Handbuch: Kapitel 4 „Das Protokoll“. Kapitel 14 „C++-Techniken“: „Partielle Spezialisierung auf einen Funktionstyp“, „Zeichenketten als Template-Argumente: `fixed_string`“, „Faltausdrücke und `sizeof...`“, „Concepts statt Typmerkmale“, „Verengung erkennen“. Kapitel 16 „Entscheidungen und Funde“: E2, E3, E27, F17.*
"""),
    step("include/remote/procedure.h", "class invocation {", "3 · invocation: ein fertig gepackter Aufruf", """
*Antwort zu 2:* Weil die Argumente dann nicht mehr leben müssen. `add(x, y)` kann Temporäre, Referenzen und Views enthalten, und der Aufruf läuft asynchron weiter, wenn der Ausdruck längst vorbei ist. Nach dem Packen gehört alles einem `sbuffer`, der bis in den Bytestrom nicht mehr kopiert wird: Er wird als Nutzlast hinter den Kopf geschrieben (Station 13). Außerdem passiert die Arbeit auf dem Thread des Aufrufers und nicht auf dem Strand der Verbindung, den sich alle Aufrufe teilen.

---

**Worauf achten**
- Eine `invocation` enthält alles, was ein Aufruf braucht: Name, gepackte Parameter, optional eine Zeitgrenze und ob die Prozedur idempotent ist. `Result` existiert nur im Typ. Es sagt `async_call`, in welchen Typ die Antwort umgewandelt wird.
- `with_timeout` ist mit `&&` qualifiziert. Es geht nur auf einem Rvalue, also direkt am Ausdruck `kv::get("x").with_timeout(100ms)`, und verschiebt `*this` in das Ergebnis, statt den Puffer zu kopieren.
- `params()` gibt es zweimal: auf einem Lvalue als Referenz, auf einem Rvalue als verschobenen Puffer. `async_call` schreibt `std::move(call).params()` und nimmt die Parameter so ohne Kopie mit.
- Eine `invocation` lässt sich kopieren, obwohl `msgpack::sbuffer` das nicht kann: Der Kopierkonstruktor schreibt die Bytes neu. So lässt sich derselbe Aufruf mehrmals abschicken.

**Frage:** Warum wäre ein `with_timeout` ohne `&&`-Qualifizierer, das `*this` verändert und eine Referenz zurückgibt, für dieses Muster schlechter?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 14 „C++-Techniken“: „Member mit Referenz-Qualifizierer“. Kapitel 16 „Entscheidungen und Funde“: E32.*
"""),
    step("examples/kv_store/kv_server.cpp", "kv_store store{", "4 · Der Server des Beispiels", """
*Antwort zu 3:* Ein `with_timeout`, das `*this` verändert und `invocation &` zurückgibt, würde bei `kv::get("x").with_timeout(…)` eine Referenz auf ein Temporäres liefern. Das ginge zwar im selben Ausdruck gut, ließe sich aber leicht in eine baumelnde Referenz speichern. Mit `&&` entsteht ein neues Objekt, in das der Puffer verschoben wird. Das ist sicher und kostet nichts.

---

**Worauf achten**
- Handler sind gewöhnliche Lambdas. Ob ein Handler sein Ergebnis direkt liefert oder als `awaitable`, erkennt der Server am Rückgabetyp (Station 22). Hier liefern alle ein `awaitable`, denn `kv_store` arbeitet auf einem eigenen Strand. Der Handler von `put` gibt einfach das `awaitable` von `store.put` weiter.
- Ob ein Handler passt, prüft das Concept `handler_for` in `add_procedure`: Er muss sich mit den Argumenten aufrufen lassen, als Werte oder als `const &`, und ein passendes Ergebnis liefern. Ein falscher Handler kompiliert nicht.
- Alle Prozeduren werden **vor** `start()` registriert. `start()` fügt `remote.procedures` hinzu (Station 38) und friert die Tabelle ein. Danach ändert sie sich nie wieder, und deshalb lesen alle Verbindungen sie ohne Sperre.
- Der `io_context` wird weiter unten in `main` von mehreren Threads betrieben. Der Speicher schützt seine `std::map` mit einem eigenen Strand (nächster Schritt).
"""),
    step("examples/kv_store/kv_store.h", "boost::asio::awaitable<void> put(", "4b · kv_store: Zustand auf einem Strand", """
Jede Methode springt mit `co_spawn(strand_, …, use_awaitable)` auf den Strand des Speichers und von dort zurück. Verschiedene Verbindungen laufen auf verschiedenen Strands. Ohne diesen Strand würden ihre Handler gleichzeitig auf die Map zugreifen.

**Frage:** Die Handler zweier Verbindungen können gleichzeitig laufen. Warum braucht `kv_store` trotzdem keinen Mutex?

*Im Handbuch: Kapitel 8 „Der Server“. Kapitel 11 „Nebenläufigkeit“. Kapitel 16 „Entscheidungen und Funde“: E19.*
"""),
    step("include/remote/client.h", "auto client::async_call(", "5 · client::async_call: der Einstieg", """
*Antwort zu 4:* Weil jede Methode die Map nur auf dem Strand des Speichers anfasst. `co_spawn(strand_, …, use_awaitable)` wechselt dorthin und danach zurück. Der Strand führt nie zwei Handler gleichzeitig aus, er ist die Sperre.

---

**Worauf achten**
- Auf dem Thread des Aufrufers passiert wenig: Zeitgrenze und Idempotenz lesen, den Namen kopieren, die Parameter herausnehmen. Hier beginnt auch die Operation (Stationen 8 und 9), dann geht die Arbeit an den Strand der Verbindung. Eine Nachrichten-ID gibt es noch nicht, sie entsteht erst dort (Station 11).
- Alles geht als `call_request` an `detail::async_call`. Das Ziel ist `impl_`, ein `shared_ptr<client_impl>`: Der Aufruf hält den Client am Leben, auch wenn der Nutzer seinen `client` vorher zerstört.
- Der Rückgabetyp ist `auto`: Was `async_call` liefert, hängt vom Completion Token ab. Mit `use_awaitable` ist es ein `awaitable<Result>`, mit `use_future` ein `std::future<Result>`, mit einem Callback nichts.
"""),
    step("include/remote/client.h", "Result client::call(", "5b · client::call: blockierend", """
`call()` ist nur `async_call` mit `use_future` und `get()`. Es blockiert den aufrufenden Thread.

**Vorsicht:** `call()` auf dem einzigen Thread, der den `io_context` betreibt, wartet für immer: Der Thread blockiert in `get()`, und niemand führt den Aufruf aus, der das Future erfüllen würde.

**Frage:** Warum kopiert `async_call` den Methodennamen in einen `std::string`, obwohl er meist auf den Namen im Typ einer Prozedur zeigt, der nie verschwindet?

*Im Handbuch: Kapitel 2 „Grundlagen“. Kapitel 3 „Architektur“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 14 „C++-Techniken“: „Completion Tokens und `async_result`“. Kapitel 16 „Entscheidungen und Funde“: E6.*
"""),

    # ---------------------------------------------------------------- Etappe II
    step("include/remote/detail/protocol.h", "// Messages follow the msgpack-rpc specification", "6 · Die Nachrichten", """
*Antwort zu 5:* Weil eine `invocation` auch von Hand gebaut werden kann, mit einem `string_view` auf irgendeinen String, und weil der Aufruf erst später auf dem Strand beginnt. Mit einem Token wie `deferred` startet die Operation sogar erst, wenn jemand sie abwartet. Bis dahin können `invocation` und String längst weg sein. Mit der Kopie ist der `call_request` in sich vollständig. Der Kommentar im Code nennt genau diesen Grund.

---

**Etappe II: Hinaus auf die Leitung.** Bevor die Tour dem Aufruf in `call_op` folgt, schaut sie sich an, wie Nachrichten aussehen. Dann folgt sie der Anfrage über die zusammengesetzte Operation und die Sitzung bis in den Bytestrom.

**Worauf achten**
- msgpack-rpc kennt drei Nachrichten, alle als msgpack-Array mit einem Typ vorne. `remote` bildet sie auf drei Structs und einen `std::variant` ab.
- `remote` erweitert das Protokoll um Benachrichtigungen, deren Namen mit `remote.` beginnen: Abbruch, Kredit und Elemente von Streams. Andere Implementierungen halten sie für Aufrufe unbekannter Prozeduren und ignorieren sie.
- Die Felder einer gelesenen Nachricht sind **Sichten** in die Zone des `object_handle`, aus dem sie stammt. Sie gelten nur, solange dieses Handle lebt. Eine Kopie der Structs kopiert nur Zeiger und Längen.
"""),
    step("include/remote/detail/protocol.h", "struct outgoing_message {", "6b · outgoing_message: eine Nachricht aus Teilen", """
Eine ausgehende Nachricht besteht aus Teilen: einem Kopf, der für diese Nachricht gepackt wird, und einer Nutzlast, die schon vorher serialisiert war. `shared_payload` teilen sich die Versuche eines Aufrufs, der erneut gesendet werden darf, und `keep_alive` hält etwas fest, bis die Nachricht geschrieben ist. Ein ausgelassener Teil ist ein leerer Puffer, `sbuffer{0}`, der nichts anfordert. Ein `msgpack::sbuffer` mit seiner Voreinstellung reserviert 8 KiB; bis 0.4.0 belegte so jede Nachricht in der Queue mindestens 16 KiB (F35).

**Frage:** Was ginge schief, wenn die Sitzung das `object_handle` einer Anfrage zerstört, bevor ihr Handler fertig ist?

*Im Handbuch: Kapitel 2 „Grundlagen“. Kapitel 4 „Das Protokoll“. Kapitel 5 „Die Verbindung“: „Eine Nachricht in zwei Teilen“. Kapitel 12 „Lebensdauer und Speicher“. Kapitel 14 „C++-Techniken“: „`std::variant` und benannte Initialisierer“.*
"""),
    step("src/protocol.cpp", "msgpack::sbuffer pack_request_header(", "7 · pack_request_header: Kopf und Nutzlast", """
*Antwort zu 6:* Die Zone würde freigegeben, und Methodenname und Parameter zeigten auf freien Speicher. Das wäre ein use-after-free, sobald jemand die Parameter umwandelt oder den Namen liest, etwa über `context::method()`. Darum hält `incoming_call` das Handle als Member `message`, solange der Aufruf läuft (Station 20).

---

Wie Nachrichten aus Teilen entstehen, beschreibt der Kommentar „Messages are assembled from parts“ in `include/remote/detail/protocol.h`.

**Worauf achten**
- `pack_array(4)` kündigt vier Elemente an, gepackt werden aber nur drei: Typ, msgid, Name. Das vierte, das Array der Parameter, liegt schon fertig im Puffer aus Station 2.
- msgpack-Werte begrenzen sich selbst. Deshalb darf ein serialisierter Wert einfach hinter einem Kopf stehen, im selben Puffer oder im nächsten Puffer eines sammelnden Schreibens (Gather-Write, Station 13). Es wird nichts erneut serialisiert und nichts kopiert.
- Die msgid ist ein `uint32_t`. msgpack wählt die kürzeste Kodierung, für kleine IDs also ein einziges Byte.
- Der Puffer bekommt gleich seine Größe: `header_overhead`, 32 Bytes für Array-Kopf, Typ, msgid und den Kopf des Strings, plus den Namen. Mit der Voreinstellung hätte er 8 KiB reserviert, die die Nachricht bis zum Schreiben hält.
- Die Funktionen für ganze Nachrichten in einem Puffer, `pack_request` und `pack_result`, benutzen nur noch die Tests.

**Frage:** Für `add(1, 2)` mit msgid 0: Wie viele Bytes hat die Anfrage, wie sehen sie aus, und welche davon stehen im Kopf, welche in der Nutzlast?

*Im Handbuch: Kapitel 4 „Das Protokoll“. Kapitel 5 „Die Verbindung“: „Eine Nachricht in zwei Teilen“.*
"""),
    step("include/remote/detail/call.h", "auto async_call(call_request request,", "8 · async_call: eine zusammengesetzte Operation", """
*Antwort zu 7:* Zehn Bytes. Der Kopf hat sieben: `94` (Array mit 4 Elementen), `00` (Typ 0, Anfrage), `00` (msgid 0), `a3 61 64 64` (String „add“ mit 3 Bytes). Die Nutzlast hat drei: `92 01 02` (Array mit den Argumenten 1 und 2). Die Nutzlast packt `operator()` schon beim Ausdruck `add(1, 2)`, den Kopf erst `start_call`, wenn die msgid feststeht.

---

Was `async_call` mitbekommt, steht im `call_request` (weiter oben in dieser Datei). Sein Ziel ist ein Client oder ein Peer (Station 35).

`async_compose` macht aus `call_op` eine Operation, die mit jedem Completion Token funktioniert. Der Handler bekommt `void(std::exception_ptr, Result)`, dieselbe Signatur wie bei `co_spawn`: Mit `use_awaitable` wird ein Fehler zur Ausnahme.
"""),
    step("include/remote/detail/call.h", "class call_op {", "8b · call_op: Start und Schluss", """
**Worauf achten**
- `operator()` läuft zweimal. Zum Start ruft `async_compose` es sofort in der initiierenden Funktion auf, also auf dem Thread, der `async_call` aufruft, mit `deferred` oder `use_awaitable` erst beim `co_await`. Zum Schluss läuft es als `finish` (Station 27) auf dem Executor des Completion Handlers, oder auf dem Strand, wenn der Handler keinen hat. Mit `co_await` ist beides der Executor der Coroutine. Mit einem Callback oder `use_future` von einem beliebigen Thread aus ist der Start auf diesem Thread.
- Erlaubt sind terminaler und partieller Abbruch, nicht totaler (siehe Frage).
- Der Zustand `call_state` wird mit dem Allocator des Handlers angelegt und bewegt sich danach nicht mehr: Die Sitzung kennt seinen `pending_call` über die Adresse.

**Frage:** Warum lässt `call_op` totalen Abbruch nicht zu?

*Im Handbuch: Kapitel 2 „Grundlagen“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 14 „C++-Techniken“: „Completion Tokens und `async_result`“, „Zugeordnete Eigenschaften“. Kapitel 16 „Entscheidungen und Funde“: E4.*
"""),
    step("include/remote/detail/strand_op.h", "void start_on_strand(", "9 · start_on_strand: vom startenden Thread auf den Strand", """
*Antwort zu 8:* Totaler Abbruch verspricht, dass die Operation keine Wirkung hatte. Das kann ein Aufruf nicht versprechen: Die Anfrage kann schon unterwegs sein und die Gegenseite den Handler schon ausgeführt haben. Partieller und terminaler Abbruch versprechen weniger, und das kann `call_op` halten. Ein Test prüft, dass totaler Abbruch ignoriert wird:

""" + run("calls ignore total cancellation") + """

---

Eine Operation von `remote` hat drei Orte. Sie beginnt auf dem Thread, der sie anstößt, denn dort ruft `async_compose` `call_op` zum ersten Mal auf. Auf dem Strand der Verbindung tut sie ihre Arbeit und wartet. Auf dem Executor des Completion Handlers nimmt sie ihr Ergebnis entgegen und ruft den Handler. Mit `co_await` sind Start und Ende auf demselben Executor, dem der Coroutine. Mit einem Callback oder `use_future` kann der Start auf einem beliebigen Thread liegen.

`strand_op.h` enthält die Bausteine, aus denen `async_call` und `stream::async_next` gebaut sind. `start_on_strand` bringt die Operation vom startenden Thread auf den Strand.

**Worauf achten**
- `dispatch` führt den ersten Schritt sofort aus, wenn der startende Thread den Strand schon hält, etwa in einem Handler, der zurückruft. Dann geht die Anfrage vor allem hinaus, was der Aufrufer danach sendet. Sonst reiht `dispatch` den Schritt beim Strand ein.
- Die Schritte auf dem Strand (`strand_step`) tragen die Operation nur weiter und rufen sie nicht auf. Ist sie gestartet, darf sie nur noch auf dem Executor des Handlers laufen: Dabei leert sie ihren Cancellation Slot, den ein Abbruch dort gerade benutzen könnte. Ihr zugeordneter Executor ist der Strand, ihr Allocator der des Handlers.
- Der Zustand ist ein `allocated_state` (weiter oben in dieser Datei). Er merkt sich den Allocator und hält mit einem Work Guard den Executor des Handlers beschäftigt, solange die Operation auf dem Strand wartet.

""" + run("a call that a handler makes goes out before what the handler sends after it") + """
"""),
    step("include/remote/detail/strand_op.h", "class cancellation_forwarder {", "9b · cancellation_forwarder: Abbruch auf den Strand", """
Ein Abbruch kommt über den Cancellation Slot, nach den Regeln von Asio auf dem Executor des Handlers. Der Zustand gehört aber dem Strand. Der `cancellation_forwarder` schickt den Abbruch deshalb mit `post` auf den Strand und zählt ihn. Der Strand zählt ihn als erledigt, wenn `cancel()` gelaufen ist.

**Frage:** Warum muss die Operation mitzählen, wie viele Abbrüche sie auf den Strand geschickt hat?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 14 „C++-Techniken“: „Zugeordnete Eigenschaften“. Kapitel 16 „Entscheidungen und Funde“: E44, E46.*
"""),
    step("include/remote/detail/strand_op.h", "struct begin_step {", "10 · Die Schritte: begin_step und wait_step", """
*Antwort zu 9:* Ein gepostetes `cancel()` hält einen Zeiger auf den Zustand. Ist der Aufruf schon fertig, wenn ein Abbruch kommt, kann `finish` laufen, bevor der Strand das `cancel()` ausgeführt hat. Gäbe `finish` den Zustand dann frei, liefe `cancel()` auf freiem Speicher. Darum fragt `finish` mit `return_after_cancellations`, ob Abbrüche ausstehen, und geht in dem Fall noch einmal über den Strand. Der führt Gepostetes der Reihe nach aus, also sind alle Abbrüche gelaufen, wenn die Operation zurückkommt.

""" + run("a cancellation that crosses the response runs before the call's state is freed") + """

---

**Worauf achten**
- Alle Arten aufzuwachen treffen sich an einem Wartepunkt, dem Timer `signal()`: Er läuft zur Frist ab, `complete()` bricht ihn ab, wenn die Antwort kommt, ein Abbruch ebenso, und vor einem erneuten Senden wird er auf die Wartezeit gestellt.
- Endet ein Aufruf sofort, etwa ohne Verbindung, geht `begin_step` mit `post` zurück statt direkt, denn er kann noch in der Funktion laufen, die die Operation startet, und die darf den Handler nicht aufrufen. Gepostet wird auf den Strand, weil der Executor des Handlers ein Inline-Executor sein kann, der kein `post` kennt.
- `wait_step` (gleich darunter) fragt `end_wait`, ob noch einmal gewartet wird: vor einem erneuten Senden und danach auf die Antwort des neuen Versuchs.

""" + run("calls that fail right away do not complete before async_call returns") + """
"""),
    step("include/remote/detail/strand_op.h", "struct return_step {", "10b · return_step: zurück zum Handler", """
`return_step` hält den Executor des Handlers beschäftigt, bis `dispatch` zurückgekehrt ist. Das ist der Fix aus Commit 237cb58, der auch diesen Test brachte:

""" + run("calls keep the executor of their completion handler busy until they have left it") + """

**Frage:** Was konnte ohne den Work Guard in `return_step` passieren?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 11 „Nebenläufigkeit“. Kapitel 16 „Entscheidungen und Funde“: E14, E45, E46, F21.*
"""),
    step("src/call.cpp", "bool call_state::send() noexcept {", "11 · call_state::send: ein Versuch", """
*Antwort zu 10:* Sobald `dispatch` die Operation beim Executor des Handlers eingereiht hat, kann ein anderer Thread sie ausführen und abschließen. Hat der `io_context` danach keine Arbeit mehr, kehrt sein `run()` zurück, und der Besitzer zerstört ihn, während dieser Thread noch in `dispatch` steckt und die Bedingungsvariable des Kontexts anstößt. ThreadSanitizer fand diesen Wettlauf unter Linux in diesem Test:

""" + run("calls keep the executor of their completion handler busy") + """

Mit dem Work Guard hat der Kontext Arbeit, bis `dispatch` zurück ist, so wie Asio es bei seinen eigenen Operationen macht.

---

`begin()` (direkt darüber) merkt sich, wie oft der Client schon geschlossen wurde, und ruft `send()`. Ein Versuch sucht zuerst die Sitzung des Ziels und übergibt ihr den Aufruf.

**Worauf achten**
- `session_of` liefert die aktuelle Sitzung des Clients oder die des Peers. Gibt es keine, scheitert der Versuch mit `not_connected`, und `retry()` entscheidet, ob es einen weiteren gibt.
- `next_request()` (gleich darunter) gibt die Parameter als Nutzlast mit. Darf der Aufruf erneut gesendet werden, liegen sie stattdessen in einem `shared_ptr`, den alle Versuche teilen.
"""),
    step("src/session.cpp", "void session::start_call(", "11b · session::start_call", """
**Worauf achten**
- `start_call` setzt die Frist, zieht eine freie msgid, packt den Kopf, trägt die **Adresse** des `pending_call` in `calls_` ein und sendet. Außer dem Eintrag in der Tabelle wird für den Aufruf nichts angelegt.
- `wake_reader()`: Eine Sitzung, die am Limit eingehender Aufrufe nicht mehr liest, muss jetzt weiterlesen. Nur sie kann die Antwort liefern (Station 29).
"""),
    step("src/session.cpp", "std::uint32_t session::allocate_msgid() {", "11c · allocate_msgid: eine freie Nachrichten-ID", """
`allocate_msgid` zählt hoch und überspringt jede ID, die noch in `calls_` steht.

**Ausprobieren:** Setze hier einen Haltepunkt und starte den Test. Der zweite Aufruf versucht msgid 7, findet sie belegt und nimmt 8.

""" + run("calls skip message IDs that are still in use") + """

**Frage:** Warum genügt es nicht, die msgid einfach hochzuzählen?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Einen Aufruf starten“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 16 „Entscheidungen und Funde“: E16, E17, F2.*
"""),
    step("src/call.cpp", "std::chrono::steady_clock::time_point deadline_after(", "12 · deadline_after: Zeit ohne Überlauf", """
*Antwort zu 11:* Nach 2³² Aufrufen läuft der Zähler über, und eine ID kann dann noch belegt sein: von einem Aufruf, der noch wartet, oder von einem aufgegebenen, dessen späte Antwort noch kommen kann. Bekäme ein neuer Aufruf diese ID, nähme er die fremde Antwort für seine. `allocate_msgid` überspringt deshalb alle IDs, die in `calls_` stehen. Neben dem Test aus 11c stellt ein zweiter den Zähler gezielt zurück:

""" + run("message IDs of abandoned calls are not reused before their responses arrive") + """

---

**Worauf achten**
- Null oder negativ heißt „keine Frist“: Der Timer läuft dann bis `time_point::max()`, also praktisch nie ab.
- `now + timeout` kann überlaufen. `steady_clock` zählt meist in Nanosekunden, und `milliseconds::max()` passt dort nicht hinein. Deshalb wird in Millisekunden verglichen, und große Werte gelten als „keine Frist“.
- Die Zeitgrenze der `invocation` hat Vorrang vor `options::call_timeout` (`value_or` in Station 11). Bei Wiederholungen gilt sie für jeden Versuch, bei Streams für jedes Warten auf ein Element.

**Frage:** Warum vergleicht der Code `timeout` mit `max() - now` in Millisekunden, statt `now + timeout` zu rechnen und auf Überlauf zu prüfen?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 14 „C++-Techniken“: „Überlauf bei `std::chrono`“. Kapitel 16 „Entscheidungen und Funde“: E18.*
"""),
    step("src/connection.cpp", "void connection::send(", "13 · connection::send", """
*Antwort zu 12:* `now + timeout` wandelt `timeout` in die Einheit der Uhr um, meist Nanosekunden. Schon diese Umwandlung kann überlaufen, und Überlauf bei vorzeichenbehafteten Ganzzahlen ist undefiniertes Verhalten. Hinterher prüfen geht also nicht. Der Vergleich in Millisekunden rechnet nur mit Werten, die sicher passen.

---

Auf einem Strom darf nur ein Schreibvorgang gleichzeitig laufen, sonst vermischen sich die Bytes zweier Nachrichten. Solange einer läuft, sammelt `send()` weitere Nachrichten in `queue_`.
"""),
    step("src/connection.cpp", "void connection::write_queued() {", "13b · write_queued: sammelndes Schreiben", """
**Worauf achten**
- `write_queued` nimmt **alles**, was sich angesammelt hat, und schreibt es mit einem `async_write` über viele Puffer: Kopf, Nutzlast, geteilte Nutzlast, für jede Nachricht. Das ist ein sammelndes Schreiben (Gather-Write). Kopiert wird dabei nichts.
- Der Completion Handler ist an den Strand gebunden (`bind_executor`), denn der Strom kann einen anderen Executor haben, etwa eine Pipe. Er hält per `shared_from_this()` die Verbindung am Leben.
"""),
    step("src/connection.cpp", "void connection::written(", "13c · written", """
Die Nachrichten bleiben in `writing_`, bis das Schreiben fertig ist. Sie besitzen die Bytes, auf die die Puffer zeigen, und ihre Anwesenheit zeigt `send()`, dass geschrieben wird. Erst `written` gibt sie frei und damit alles, was ihr `keep_alive` hält.
"""),
    step("src/connection.cpp", "void connection::fail(", "13d · fail", """
Scheitert ein Schreibvorgang, während die Verbindung offen ist, merkt sich `fail` den Fehler in `write_error_` und schließt. Die Leseschleife meldet ihn dann den wartenden Aufrufen, statt des `operation_aborted`, mit dem ihr Lesen nur deshalb endete (Station 18).

Startet ein Schreibvorgang gar nicht, etwa weil die Puffer keinen Speicher bekommen, fängt `write_queued` die Ausnahme und endet ebenso in `fail`. Weitergeben darf es sie nicht: Es läuft oft in der Coroutine, die einen Aufruf bedient, und die verwirft Ausnahmen. Bis nach 0.4.0 blieb `writing_` dann gefüllt, und die Verbindung schrieb nie wieder (F43).

**Frage:** Was bringt das sammelnde Schreiben bei vielen gleichzeitigen Aufrufen, und warum ändert es bei Aufrufen, die einer nach dem anderen kommen, nichts?

*Im Handbuch: Kapitel 5 „Die Verbindung“: „Alles auf einmal schreiben“. Kapitel 12 „Lebensdauer und Speicher“. Kapitel 15 „Build, Tests und Werkzeuge“: „Benchmark“. Kapitel 16 „Entscheidungen und Funde“: E13, F43.*
"""),

    # ---------------------------------------------------------------- Etappe III
    step("src/server.cpp", "static boost::asio::awaitable<void> accept(", "14 · accept: Verbindungen annehmen", """
*Antwort zu 13:* Solange ein Schreibvorgang läuft, sammeln sich neue Nachrichten, und der nächste schreibt sie alle mit einem Systemaufruf statt mit einem je Nachricht. Im Benchmark aus Commit e09122b stieg der Durchsatz mit 64 Aufrufen in Bearbeitung von etwa 38 000 auf etwa 212 000 Aufrufe pro Sekunde. Wartet dagegen jeder Aufruf auf seine Antwort, bevor der nächste beginnt, liegt nie mehr als eine Nachricht in der Queue, und es gibt nichts zu sammeln: rund 30 000 Aufrufe pro Sekunde vorher wie nachher.

---

**Etappe III: Auf der anderen Seite.** Die Anfrage ist unterwegs. Diese Etappe zeigt, wie die Gegenseite sie liest, prüft, dem richtigen Handler gibt und die Antwort baut. Die Gegenseite ist hier ein Server, aber fast alles, was folgt, ist Code der Sitzung und läuft auf einem Client genauso, wenn der Server ihn zurückruft.

**Worauf achten**
- `TCP_NODELAY` setzen `accept` und auf dem Client `open`, beide mit `disable_nagle` (in `include/remote/detail/tcp.h`), nicht mehr die Verbindung. Die kennt nur noch einen Bytestrom, der kein TCP sein muss (Station 39).
- Schlägt `accept` fehl, meist weil die Dateideskriptoren ausgehen, wartet die Schleife 100 ms, statt im Kreis zu laufen.
"""),
    step("src/server.cpp", "bool add_session(any_stream stream) {", "14b · add_session: eine Sitzung je Verbindung", """
**Worauf achten**
- Jede Verbindung bekommt **ihren eigenen Strand** und eine Sitzung. Alles, was zu ihr gehört, läuft darauf: Lesen, Schreiben, Handler. Verschiedene Verbindungen laufen parallel. Ein schon verbundener Strom aus `server::serve(stream)` kommt über dieselbe Funktion an.
- Der Mutex schützt `sessions_` und `stopped_`. Die Prüfung von `stopped_` unter dem Mutex schließt das Rennen mit `stop()`. Der Completion Handler von `run` hält die Sitzung, damit keine andere Sitzung ihre Adresse bekommt, den Schlüssel in `sessions_`, bevor der Eintrag gelöscht ist.

**Frage:** Der Acceptor des Servers läuft auf einem Strand. Warum schützt trotzdem ein Mutex `sessions_` und `stopped_`?

*Im Handbuch: Kapitel 8 „Der Server“. Kapitel 11 „Nebenläufigkeit“. Kapitel 16 „Entscheidungen und Funde“: E9, E23, E24.*
"""),
    step("src/connection.cpp", "connection::connection(", "15 · Die Verbindung entsteht", """
*Antwort zu 14:* Weil diese Daten zu keinem einzelnen Strand gehören. Sitzungen enden auf ihren eigenen Strands und tragen sich dort aus, `serve()` darf von jedem Thread kommen, `stop()` und `async_stop()` ebenso. Alles über einen Strand zu leiten, hieße, jedes Ende einer Verbindung erst dorthin zu schicken. Der Mutex wird nur kurz genommen: beim Annehmen, beim Ende einer Verbindung und beim Stoppen.

---

Der Konstruktor gibt dem Unpacker zwei Dinge mit: eine Funktion, die für große Werte entscheidet, ob sie kopiert werden, und die Grenzen. Beide stehen weiter oben in der Datei, ebenso die Größe eines Lesevorgangs, `read_size`.

Die Verbindung bekommt einen `any_stream` und den Strand ihrer Sitzung. Ob darunter TCP, ein Unix-Socket, TLS oder eine Pipe liegt, sieht sie nicht.
"""),
    step("src/connection.cpp", "bool reference_large_payloads(", "15b · Referenzen in den Lesepuffer", """
Strings, Binärdaten und Erweiterungen ab 64 KiB werden nicht in die Zone kopiert, sondern bleiben im Lesepuffer, und die Zone hält den Puffer fest. Kleine Werte werden kopiert, damit eine Anfrage von ein paar Bytes keinen 64-KiB-Puffer festhält.
"""),
    step("src/connection.cpp", "msgpack::unpack_limit limits_for(", "15c · Grenzen gegen Speicherangriffe", """
msgpack reserviert Speicher für alle Elemente eines Arrays, sobald es den Kopf liest. Ohne Grenze könnten ein paar Bytes Gigabytes anfordern. `max_elements` begrenzt das, das Minimum 4 sorgt dafür, dass gültige Nachrichten nie abgelehnt werden, und `max_depth` erlaubt 32 Ebenen der Verschachtelung.

**Vorsicht:** msgpack prüft die Grenzen für str, bin und ext nur bei kopierten Werten. Referenzierte Werte bremst erst die Byte-Zählung in `receive()` (Station 16). Beide Mechanismen zusammen ergeben die Grenze.

**Frage:** Warum ist `max_elements` nach unten auf 4 begrenzt?

*Im Handbuch: Kapitel 5 „Die Verbindung“: „Der Konstruktor“, „Grenzen“, „Referenzen in den Lesepuffer“. Kapitel 16 „Entscheidungen und Funde“: E11, E12, F1, F3, F13.*
"""),
    step("src/connection.cpp", "boost::asio::awaitable<msgpack::object_handle> connection::receive()", "16 · receive: Nachrichten aus dem Bytestrom", """
*Antwort zu 15:* Weil schon eine Nachricht von msgpack-rpc ein Array mit vier Elementen ist. Mit einer kleineren Grenze würde jede Anfrage und jede Antwort abgelehnt. Kleinere Werte würden die Verbindung also unbrauchbar machen, statt sie zu schützen.

---

Ein Bytestrom liefert Bytes, keine Nachrichten. `receive()` macht daraus Nachrichten:

**Worauf achten**
- **Zuerst parsen, dann lesen.** Ein Lesevorgang kann mehrere Nachrichten enthalten, wenn die Gegenseite Anfragen hintereinander schickt. Darum versucht `next()` es zuerst mit dem, was schon im Puffer liegt.
- **Bytes zählen.** `message_size_` sammelt die verbrauchten Bytes der aktuellen Nachricht über mehrere Lesevorgänge. `pending` addiert die Bytes, die der Unpacker noch zurückhält, etwa den Inhalt eines langen Strings.
- **Fehler übersetzen.** `size_overflow` (eine Grenze aus Station 15) wird zu `message_too_large`, jeder andere Parserfehler zu `protocol_error`. Die Reihenfolge der `catch`-Blöcke ist wichtig, weil `size_overflow` von `unpack_error` erbt.
- **Lesen in den Puffer des Unpackers.** `reserve_buffer` und `buffer_consumed` lassen den Strom direkt in den Puffer des Unpackers schreiben, ohne Zwischenkopie.

**Ausprobieren:** Vertausche die beiden `catch`-Blöcke. Clang warnt sofort, dass der zweite Handler nie erreicht wird, und mit `REMOTE_WARNINGS_AS_ERRORS` bricht der Build ab. Ohne diese Option schlagen diese beiden Tests fehl, weil der Fehler jetzt `protocol_error` heißt statt `message_too_large`:

""" + run("clients reject oversized responses") + """

""" + run("clients reject responses with more elements than max_elements") + """

**Frage:** Ein Angreifer schickt den Kopf eines Strings, der 4 GiB ankündigt, und dann tröpfchenweise Daten. Wann und wodurch wird die Verbindung geschlossen?

*Im Handbuch: Kapitel 5 „Die Verbindung“: „Nachrichten lesen: `receive()`“. Kapitel 16 „Entscheidungen und Funde“: E10.*
"""),
    step("src/protocol.cpp", "message parse_message(", "17 · parse_message: Prüfen und Zerlegen", """
*Antwort zu 16:* Der Kopf allein schadet nicht: Der String wird referenziert, also prüft msgpack seine Grenze nicht, und der Unpacker wartet einfach auf die Daten. `receive()` zählt aber die verbrauchten Bytes plus die im Puffer wartenden (`pending`). Sobald diese Summe `max_message_size` überschreitet, wirft `receive()` `message_too_large`, und die Verbindung wird geschlossen. Das passiert nach höchstens `max_message_size` Bytes, nicht erst nach 4 GiB.

---

**Worauf achten**
- Jede Nachricht wird vollständig geprüft, bevor jemand sie benutzt: Array, Typ, Anzahl der Elemente, Typ jedes Feldes. Ein Fehler ist immer `protocol_error` und beendet die Verbindung.
- Benannte Initialisierer (`.msgid = …`) machen die Zuordnung der Felder lesbar und sind seit C++20 erlaubt.
- Der Methodenname wird **nicht kopiert**. `parse_method` (weiter oben) liefert eine View in die Nachricht. Das erspart pro Anfrage einen `std::string`.

**Frage:** Was passiert mit einer Antwort (Typ 1), die beim Server ankommt?

*Im Handbuch: Kapitel 4 „Das Protokoll“. Kapitel 14 „C++-Techniken“: „`std::variant` und benannte Initialisierer“.*
"""),
    step("include/remote/detail/session.h", "/// One connection, seen the same way from both of its ends", "18 · Die Sitzung", """
*Antwort zu 17:* `parse_message` akzeptiert sie als gültige Antwort, und `dispatch` gibt sie an `on_response`, denn auch ein Server macht Aufrufe, über einen Peer. Wartet kein Aufruf auf diese msgid, wird sie verworfen. Die Verbindung bleibt offen.

---

Eine Sitzung ist eine Verbindung, von einem Ende aus gesehen. Client und Server benutzen dieselbe Klasse und unterscheiden sich nur darin, wie sie Sitzungen anlegen. Deshalb kann jede Seite aufrufen und aufgerufen werden.
"""),
    step("src/session.cpp", "boost::asio::awaitable<boost::system::error_code> session::run(", "18b · session::run: die Leseschleife beider Seiten", """
**Worauf achten**
- `run` ist eine statische Coroutine mit `self` als `shared_ptr` per Wert. Sie hält die Sitzung am Leben, solange sie liest.
- Vor jedem Lesen fragt die Schleife, ob sie pausieren muss (Gegendruck, Station 29). Dann wartet sie auf `read_gate_`, einen Timer als Signal.
- Endet die Verbindung, aus welchem Grund auch immer, schließt `run` sie, lässt die eigenen wartenden Aufrufe mit dem Grund scheitern und bricht die Handler der Gegenseite ab. Den Grund gibt `run` dem Besitzer zurück: Der Server trägt die Sitzung aus, der Client entscheidet über das Wiederverbinden (Station 31).
- Den Grund bestimmt zuerst die Ausnahme: Eine `system_error` bringt ihren Code mit, jede andere übersetzt `error_code_for`, Speichermangel etwa in `not_enough_memory`. Dann zählt ein gescheiterter Schreibvorgang: Sein Fehler aus `write_error()` ersetzt das `operation_aborted` des Lesens. Eine Ausnahme beim Starten eines Lesevorgangs entstünde außerhalb des Rumpfs der Coroutine, denn Asio startet ihn erst, wenn sie angehalten ist; `any_stream` macht daraus deshalb den Fehler, mit dem das Lesen endet (Station 39, F42).

**Frage:** Warum bricht `run` am Ende die laufenden Handler ab, statt sie zu Ende laufen zu lassen?

*Im Handbuch: Kapitel 3 „Architektur“. Kapitel 5 „Die Verbindung“: „Ausnahmen beim Starten einer Operation“. Kapitel 6 „Die Sitzung“: „Eine Klasse für beide Enden“, „Die Leseschleife“, „Das Ende einer Verbindung“. Kapitel 16 „Entscheidungen und Funde“: E37, E64.*
"""),
    step("src/session.cpp", "void session::dispatch(msgpack::object_handle handle) {", "19 · dispatch: Antworten, Anfragen, Benachrichtigungen", """
*Antwort zu 18:* Weil niemand mehr ihre Antworten empfängt: Die Verbindung ist zu, und `send()` verwirft, was danach kommt. Ein Handler, der noch auf etwas wartet, täte nur Arbeit, die keiner sieht. Der Abbruch erreicht ihn über seinen Cancellation Slot, und `context::cancelled()` meldet ihn auch synchronen Handlern.

""" + run("handlers are cancelled when their connection is lost") + """

---

**Worauf achten**
- Antworten gehen an `on_response` (Station 25), Anfragen und Benachrichtigungen an Handler. Jeder Aufruf bekommt seine eigene Coroutine, damit ein Handler, der wartet, die Aufrufe hinter ihm nicht aufhält. Antworten können deshalb in anderer Reihenfolge zurückgehen, als die Anfragen kamen.
- Am Limit der Aufrufe in Bearbeitung und während die Sitzung ausläuft, findet eine Anfrage keinen Platz und wird abgelehnt. Eine Benachrichtigung, die man nicht ablehnen kann, wird verworfen.
- Die eigenen Benachrichtigungen von `remote` werden auch am Limit behandelt: Ein Abbruch kann einen Platz freimachen, und Streams haben ihre Plätze schon.
- Die Views im `request` zeigen in die Zone, und das Verschieben des Handles bewegt nur den Zeiger auf die Zone. Die Views bleiben gültig.
"""),
    step("src/session.cpp", "// The cancellation slot of the coroutine refers to the call's signal", "19b · start: eine Coroutine je Aufruf", """
Jeder Aufruf bekommt seine eigene Coroutine. `start` bindet ihren Cancellation Slot an das Signal des Aufrufs.

**Frage:** Warum hält der leere Completion Handler, den `start` an `co_spawn` gibt, eine Kopie des Aufrufs fest?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Die Leseschleife“, „Jeder Aufruf in seiner eigenen Coroutine“. Kapitel 16 „Entscheidungen und Funde“: E22.*
"""),
    step("include/remote/detail/session.h", "struct incoming_call : std::enable_shared_from_this<incoming_call> {", "20 · incoming_call: ein eingehender Aufruf", """
*Antwort zu 19:* Der Cancellation Slot der Coroutine gehört zum `cancellation_signal` im `incoming_call`. Asio benutzt diesen Slot, bis die ganze Operation abgeschlossen ist, also auch noch, nachdem der Frame von `serve_request` mit seinem Parameter `call` zerstört ist. Hielte niemand sonst den Aufruf, wäre das Signal dann schon weg. Der Completion Handler lebt bis zum Schluss, mit ihm die Kopie des `shared_ptr` und damit das Signal. Der Kommentar im Code sagt genau das: Der Aufruf überlebt die Coroutine.

---

**Worauf achten**
- `incoming_call` hält das Handle der Nachricht. Methodenname und Parameter zeigen in dessen Zone, also leben sie genau so lange wie der Aufruf.
- Der Kontext ist ein Member. Ein Handler, der `remote::context &` nimmt, bekommt eine Referenz darauf (Station 35).
- `owner` ist ein `weak_ptr`. Der Platz wird erst frei, wenn die Antwort geschrieben ist, und das kann nach dem Ende der Sitzung sein. Dann findet der Deleter keine Sitzung mehr und tut nichts.
"""),
    step("src/session.cpp", "incoming_call::incoming_call(", "20b · Der Platz", """
Der Konstruktor belegt einen Platz unter den Aufrufen in Bearbeitung. Der Platz ist ein `shared_ptr<void>` ohne Objekt, nur mit einem Deleter, der den Platz wieder freigibt, sobald die letzte Kopie zerstört ist.

**Frage:** Warum ist der Platz ein eigener `shared_ptr<void>`, statt dass der Destruktor von `incoming_call` den Zähler herunterzählt?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Eingehende Aufrufe“, „Gegendruck“. Kapitel 12 „Lebensdauer und Speicher“. Kapitel 16 „Entscheidungen und Funde“: E40.*
"""),
    step("include/remote/server.h", "void server::add_procedure(", "21 · add_procedure: die Typlöschung beginnt", """
*Antwort zu 20:* Weil Speicher und Platz verschieden lange gebraucht werden. Die Anfrage, also Handle und Zone, wird frei, sobald der Handler fertig ist. Der Platz muss belegt bleiben, bis die Antwort geschrieben ist: `serve_request` gibt ihn der Antwort als `keep_alive` mit, und erst `written` gibt ihn frei (Station 13). Sonst könnte eine Gegenseite, die ihre Antworten nicht liest, beliebig viele Antworten in der Schreib-Queue anstauen, ohne dass sie als Aufrufe in Bearbeitung zählen.

---

**Worauf achten**
- Hier wird aus vielen Handler-Typen ein einziger: `procedure_handler` (in `include/remote/detail/handler.h`) nimmt den Kontext und die Parameter als msgpack-Objekt und liefert ein `awaitable`, das das gepackte Ergebnis ergibt.
- Ob der Handler passt, entscheiden die Constraints von `add_procedure`: `handler_for`, und der Name darf nicht mit `remote.` beginnen. Ein falscher Handler wird gar nicht erst ausgewählt, und die Fehlermeldung nennt das verletzte Concept.
"""),
    step("include/remote/detail/handler.h", "procedure_handler make_handler(Handler handler) {", "21b · make_handler", """
`make_handler` baut das Lambda, das zum `procedure_handler` wird. `std::decay_t<Args>`: Aus `const std::string &` wird `std::string`. Die umgewandelten Argumente gehören dem Tupel, nicht der Nachricht.
"""),
    step("include/remote/detail/unique_function.h", "class unique_function<R(Args...)> {", "21c · unique_function", """
`unique_function` ist wie `std::function`, verlangt aber kein kopierbares Funktionsobjekt. Ein Handler, der etwa einen `std::unique_ptr` besitzt, passt direkt hinein. Ist er höchstens drei Zeiger groß und ohne Ausnahme verschiebbar, liegt er im Objekt selbst, sonst auf dem Heap.

**Frage:** Wo genau geht die Typinformation verloren, und was weiß die Sitzung danach noch über einen Handler?

*Im Handbuch: Kapitel 8 „Der Server“. Kapitel 14 „C++-Techniken“: „Typlöschung“, „`unique_function`: Funktionen, die nur verschoben werden“, „Bedingung oder `static_assert`“. Kapitel 16 „Entscheidungen und Funde“: E20, E21, E28.*
"""),
    step("include/remote/detail/handler.h", "Tuple convert_arguments(", "22 · convert_arguments", """
*Antwort zu 21:* Im Konstruktor von `unique_function`, wenn das Lambda aus `make_handler` zum `procedure_handler` wird. Er legt das Lambda ab, im Objekt oder auf dem Heap, und merkt sich eine Tabelle mit drei Funktionszeigern zum Aufrufen, Verschieben und Zerstören. Die Sitzung kennt danach nur den Namen, unter dem der Handler in der Handler-Tabelle steht, und die feste Signatur: Kontext und msgpack-Parameter hinein, `awaitable<sbuffer>` heraus. Signatur, Argumenttypen und Ergebnistyp stecken im Code, den das Lambda beim Übersetzen erzeugt hat.

---

**Worauf achten**
- `convert_arguments` prüft zuerst die Anzahl, dann wandelt msgpack das Array in das Tupel um. Beide Fehler werden zu `invalid_arguments`, das die Sitzung als Fehlercode 5 meldet.
- Die Umwandlung passiert **eifrig** im Lambda aus Station 21, also bevor der Handler läuft. Ein Argumentfehler kann deshalb nie mit einem Fehler des Handlers verwechselt werden.
"""),
    step("include/remote/detail/handler.h", "decltype(auto) call_handler(", "22b · call_handler: mit oder ohne Kontext", """
`call_handler` entscheidet zur Übersetzungszeit, ob der Handler den Kontext als erstes Argument bekommt: genau dann, wenn er ohne ihn nicht aufrufbar ist.
"""),
    step("include/remote/detail/handler.h", "boost::asio::awaitable<msgpack::sbuffer> invoke(Handler *handler", "22c · invoke: vier Fälle", """
`invoke` unterscheidet mit `if constexpr` vier Fälle: Ergebnis `void` oder nicht, Handler synchron oder `awaitable`. Nur der passende Zweig wird übersetzt. Den Handler bekommt es als Zeiger in die Handler-Tabelle, die sich nicht mehr ändert und jeden Aufruf überlebt, die Argumente per Wert in seinen Frame.

**Frage:** Was passiert, wenn der Server `kv.get` mit einer eigenen Deklaration registriert, die `int` statt `std::string` erwartet, der Client aber `kv_api.h` benutzt?

*Im Handbuch: Kapitel 8 „Der Server“. Kapitel 9 „Kontext und Peer: Aufrufe in beide Richtungen“. Kapitel 14 „C++-Techniken“: „`if constexpr`“, „`if constexpr` mit requires-Ausdruck“. Kapitel 16 „Entscheidungen und Funde“: E20, E30.*
"""),
    step("src/session.cpp", "boost::asio::awaitable<void> session::serve_request(", "23 · serve_request: ausführen und antworten", """
*Antwort zu 22:* Der Client packt einen String. Auf dem Server scheitert `as<Tuple>()` in `convert_arguments`, und der Aufruf endet mit `invalid_arguments` („argument type mismatch“). Der Compiler bemerkt das nicht, weil Server und Client verschiedene Deklarationen benutzen. Die gemeinsame Header-Datei ist genau dazu da, das zu verhindern.

---

**Worauf achten**
- `scope_exit` trägt den Aufruf auf **jedem** Weg aus `incoming_` aus. Ist die Antwort unterwegs, gibt es nichts mehr abzubrechen.
- `handlers_->find(call->method)` sucht, ohne einen `std::string` zu bauen: Hash und Vergleich sind „transparent“ (nächster Schritt).
- Jeder Weg endet mit genau einer Antwort: Ergebnis, `unknown_procedure`, `invalid_arguments` oder `procedure_failed` mit dem Text der Ausnahme. Auch ein abgebrochener Aufruf wird beantwortet.
- Die Antwort ist eine `outgoing_message`: der Kopf `[1, msgid, nil,` und als Nutzlast das Ergebnis, so wie `invoke` es serialisiert hat. Dazu kommt der Platz als `keep_alive`.
"""),
    step("include/remote/detail/handler.h", "/// Lets a handler_table be searched", "23b · Heterogene Suche", """
Die Suche mit einem `string_view` in einer Tabelle mit `std::string`-Schlüsseln geht dank heterogener Suche: Der Hash hat `is_transparent`, der Vergleich ist `std::equal_to<>`.

**Frage:** Was ist der Unterschied zwischen dem Aufruf `it->second(call->context, call->params)` und dem `co_await` in der Zeile darunter? Wann läuft der Handler wirklich?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Eine Anfrage bedienen“. Kapitel 14 „C++-Techniken“: „Heterogene Suche“, „RAII für beliebige Aufräumarbeit“. Kapitel 16 „Entscheidungen und Funde“: E8.*
"""),

    # ---------------------------------------------------------------- Etappe IV
    step("src/protocol.cpp", "msgpack::sbuffer pack_result_header(", "24 · Antworten packen", """
*Antwort zu 23:* `it->second(…)` ruft das Lambda aus `make_handler`: Es wandelt die Argumente um, eifrig und mit möglichem `invalid_arguments`, und erzeugt das `awaitable` von `invoke`. Ein `awaitable` ist aber lazy: Der Rumpf von `invoke` und damit der Handler läuft erst bei `co_await`. Ausnahmen des Handlers kommen deshalb aus dem `co_await`, Argumentfehler schon aus der Zeile davor. Beide landen im selben `try`.

---

**Etappe IV: Der Rückweg.** Die Antwort ist gepackt und unterwegs. Diese Etappe führt sie zurück zum Aufrufer: in dieselbe Leseschleife, nur auf der anderen Seite.

Erfolg: `[1, msgid, nil, result]`. Der Kopf endet mit `nil`, das Ergebnis folgt als Nutzlast, wie die Parameter einer Anfrage.
"""),
    step("src/protocol.cpp", "msgpack::sbuffer pack_error(", "24b · Fehlerobjekte packen", """
**Worauf achten**
- Fehler: `[1, msgid, [code, message], nil]`, ganz in einem Puffer. Das Fehlerobjekt ist eine Festlegung von `remote`. Die Spezifikation von msgpack-rpc lässt seinen Inhalt offen.
- Die Codes 4, 5, 6, 10 und 11 gehören damit zum Format auf der Leitung und dürfen sich nie ändern. 10 (`overloaded`) und 11 (`shutting_down`) schickt `refuse()` (Station 29).

**Frage:** Welche Codes aus `remote::error` können über die Leitung gehen, und welche entstehen nur lokal?

*Im Handbuch: Kapitel 4 „Das Protokoll“. Kapitel 13 „Fehler“. Kapitel 16 „Entscheidungen und Funde“: E7.*
"""),
    step("src/session.cpp", "void session::on_response(", "25 · on_response: die Antwort findet ihren Aufruf", """
*Antwort zu 24:* Über die Leitung gehen `unknown_procedure` (4), `invalid_arguments` (5), `procedure_failed` (6), `overloaded` (10) und `shutting_down` (11). Nur lokal entstehen `not_connected`, `protocol_error`, `message_too_large`, `invalid_result`, `timed_out` und `too_many_refusals`. `msgid_in_use` (9) meldet `remote` gar nicht mehr, seit Aufrufe belegte IDs überspringen.

---

**Worauf achten**
- Die msgid führt in `calls_`. Steht sie dort nicht, hat niemand nach dieser Antwort gefragt, und sie wird verworfen.
- Der Eintrag wird in jedem Fall gelöscht: Mit der Antwort ist die msgid wieder frei. Steht im Eintrag `nullptr`, wurde der Aufruf aufgegeben (Station 26), und die späte Antwort wird verworfen.
- Bei Erfolg wandert das ganze Handle in den `pending_call`, `result` zeigt in seine Zone. Ein Fehlerobjekt wird gleich zur Ausnahme (Station 27).
"""),
    step("src/call.cpp", "void pending_call::complete() {", "25b · complete", """
`complete()` setzt nur `done` und bricht den Timer ab. Der wartende Aufruf läuft **nicht sofort** weiter, sondern erst, wenn der Strand frei ist und sein `wait_step` an der Reihe ist.

**Frage:** Warum bleibt der Eintrag eines aufgegebenen Aufrufs in `calls_` stehen, statt sofort gelöscht zu werden?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Die Antwort“, „Aufgeben“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 16 „Entscheidungen und Funde“: E17, F18.*
"""),
    step("src/call.cpp", "bool call_state::end_wait(", "26 · end_wait: aufwachen und entscheiden", """
*Antwort zu 25:* Weil seine Antwort noch kommen kann. Solange der Eintrag steht, ist die msgid belegt, und `allocate_msgid` vergibt sie nicht neu. Löschte man ihn, könnte ein neuer Aufruf die ID bekommen und die späte Antwort des alten für seine eigene halten. Dazu kommt: Den Eintrag nur auf `nullptr` zu setzen, braucht keine Allokation und kann nicht scheitern, `end_call` bleibt also `noexcept`. Erst die Antwort oder das Ende der Verbindung löscht ihn.

---

**Worauf achten**
- `wait_step` ruft `end_wait`, wenn das Warten endet. War es das Warten vor einem erneuten Senden, wird gesendet, außer der Aufruf wurde inzwischen abgebrochen.
- Sonst entscheidet `done`, nicht `ec`: `done` gesetzt heißt Antwort oder Verbindungsende, und in `call_.error` steht, was zu melden ist. Ohne `done` war es die Frist (`timed_out`) oder ein Abbruch (`operation_aborted`).
- Ohne Antwort wird der Aufruf aufgegeben: `abandon_call` trägt ihn aus, lässt die msgid reserviert und schickt `remote.cancel`, damit die Gegenseite ihren Handler abbricht (Station 28).
- Ist ein Fehler da, fragt `end_wait` zum Schluss `retry()`, ob es einen weiteren Versuch gibt (Station 30).

**Frage:** Läuft die Frist ab und kommt im selben Moment die Antwort: Welches Ergebnis bekommt der Aufrufer, und warum ist das korrekt?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Aufgeben“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 16 „Entscheidungen und Funde“: E14.*
"""),
    step("include/remote/detail/call.h", "void finish(Self &self) {", "27 · call_op::finish: das Ergebnis beim Aufrufer", """
*Antwort zu 26:* Das hängt davon ab, was zuerst auf dem Strand läuft, und beide Ausgänge sind stimmig. Läuft `on_response` zuerst, ist `done` gesetzt, und der Aufrufer bekommt das Ergebnis, auch wenn der Handler des abgelaufenen Timers schon in der Warteschlange stand: `end_wait` prüft `done`, nicht `ec`. Läuft `end_wait` zuerst, wird der Aufruf mit `timed_out` aufgegeben, sein Eintrag bleibt mit `nullptr` stehen, und die Antwort, die gleich danach kommt, wird verworfen. Ein Ergebnis zusammen mit `timed_out` oder eine Antwort beim falschen Aufruf kann es nicht geben.

---

**Worauf achten**
- `finish` läuft auf dem Executor des Completion Handlers, dorthin hat `return_step` die Operation gebracht. Stehen noch weitergeleitete Abbrüche aus, geht es zuerst noch einmal über den Strand (Station 9).
- Der Zustand wird freigegeben, **bevor** der Handler läuft. Er liegt im Speicher des Allocators des Handlers, und der Handler soll diesen Speicher wiederverwenden können.

""" + run("calls allocate with the allocator associated with their completion handler") + """
"""),
    step("include/remote/detail/result.h", "T convert_value(const msgpack::object &value) {", "27b · Umwandeln in den deklarierten Typ", """
Schlägt die Umwandlung fehl, passt die Gegenseite nicht zur Deklaration, und der Aufruf scheitert mit `invalid_result`.
"""),
    step("src/protocol.cpp", "std::exception_ptr make_exception(", "27c · make_exception: Fehler der Gegenseite", """
Hat die Gegenseite einen Fehler geschickt, hat `on_response` schon eine Ausnahme daraus gemacht. Aus dem Fehlerobjekt werden nur die Codes übernommen, die über die Leitung gehen dürfen. Alles andere wird `procedure_failed` mit dem Text der Gegenseite. So kann eine fremde Gegenseite keine lokalen Codes wie `timed_out` vortäuschen. Ein bloßer String, wie andere Implementierungen ihn schicken, wird ebenso verstanden.

**Frage:** Wie prüft ein Aufrufer, ob ein Aufruf an einer unbekannten Prozedur gescheitert ist, und wie, ob er ihn erneut senden darf?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 12 „Lebensdauer und Speicher“. Kapitel 13 „Fehler“. Kapitel 16 „Entscheidungen und Funde“: E5, E15.*
"""),

    # ---------------------------------------------------------------- Etappe V
    step("src/call.cpp", "void call_state::cancel() noexcept {", "28 · Abbruch: auf dem Strand", """
*Antwort zu 27:* Mit `use_awaitable` fängt er `boost::system::system_error` und vergleicht `e.code() == remote::error::unknown_procedure`. `e.what()` enthält zusätzlich die Meldung der Gegenseite. Mit einem Callback-Token bekommt er den `exception_ptr` und wirft ihn dafür neu. Ob erneutes Senden hilft, sagt der Vergleich mit den Bedingungen: `e.code() == remote::condition::retryable`, und ob der Aufruf sicher nicht lief, `remote::condition::not_executed` (Station 34).

---

**Etappe V: Die Ränder.** Der Weg eines Aufrufs ist vollständig. Diese Etappe besucht die Stellen, an denen es anders läuft: Abbruch, volle Verbindungen, Wiederholung, Wiederverbinden, Schließen, Stoppen und Fehler.

Der weitergeleitete Abbruch (Station 9) kommt auf dem Strand in `cancel()` an. `abort()` setzt `cancelled_` und bricht den Timer ab. Dann läuft der gewohnte Weg: `wait_step`, `end_wait`, `abandon_call`.
"""),
    step("src/session.cpp", "void session::abandon_call(", "28b · abandon_call: remote.cancel", """
`abandon_call` trägt den Aufruf aus, lässt seine msgid reserviert und schickt `remote.cancel` mit der msgid. Eine abgelaufene Frist geht denselben Weg.
"""),
    step("src/session.cpp", "void session::on_cancel(", "28c · on_cancel: auf der Gegenseite", """
Die Gegenseite sucht die msgid in `incoming_`. Findet sie den Aufruf, löst `incoming_call::cancel` (weiter oben) über sein `cancellation_signal` einen terminalen Abbruch aus: Die Operation, auf die der Handler wartet, scheitert mit `operation_aborted`. Synchrone Handler sehen `context::cancelled()`.

Ist der Aufruf schon beantwortet, ist er nicht mehr eingetragen, und der Abbruch verpufft.

**Frage:** Warum schickt die Gegenseite auch auf einen abgebrochenen Aufruf eine Antwort?

*Im Handbuch: Kapitel 2 „Grundlagen“. Kapitel 6 „Die Sitzung“: „Abbruch über die Leitung“. Kapitel 9 „Kontext und Peer: Aufrufe in beide Richtungen“. Kapitel 16 „Entscheidungen und Funde“: E41.*
"""),
    step("include/remote/options.h", "/// The number of calls from the other side that one connection handles at a time", "29 · Gegendruck: max_in_flight", """
*Antwort zu 28:* Weil der Aufrufer die msgid reserviert hält, bis eine Antwort kommt (Station 25). Ohne Antwort bliebe sie für immer belegt. Außerdem weiß keine Seite, ob der Abbruch ankam, bevor der Handler fertig war: Die Antwort ist das eine Ereignis, das den Aufruf auf beiden Seiten abschließt. Der Kommentar in `serve_request` sagt es so: „Even a cancelled request is answered“.

---

Eine Verbindung bearbeitet höchstens `max_in_flight` Aufrufe der Gegenseite, voreingestellt 1024. Am Limit hört `run` auf zu lesen. Was die Gegenseite dann schickt, bleibt im Puffer des Transports, und TCP bremst sie.
"""),
    step("src/session.cpp", "bool session::must_pause_reading() const noexcept {", "29b · must_pause_reading", """
Ausnahme: Wartet diese Seite selbst auf Antworten oder auf Kredit für einen Stream, liest sie weiter, denn nur der Leser kann beides liefern. Neue Aufrufe der Gegenseite lehnt sie dann mit `overloaded` ab, Benachrichtigungen verwirft sie.
"""),
    step("src/session.cpp", "void session::refuse(", "29c · refuse und end_in_flight", """
**Worauf achten**
- `refuse` antwortet mit `overloaded`, oder mit `shutting_down`, wenn die Sitzung ausläuft.
- Auch Ablehnungen kosten Speicher. Jede trägt bis zu ihrem Schreiben eine Kopie von `refusal_token_` in `keep_alive`, sodass `use_count() - 1` die ungeschriebenen zählt. Stehen schon `max_queued_refusals` in der Queue, wirft `refuse` `too_many_refusals`, und die Verbindung endet. Eine Gegenseite, die Anfragen schickt, aber nichts liest, kann diese Seite so nicht zum Puffern ohne Grenze bringen (F34).
- `end_in_flight` gibt einen Platz frei und weckt den Leser. Läuft die Sitzung aus und war das der letzte Aufruf, weckt es auch `watch_drain` (Station 33).
- `overloaded` gehört zu den Bedingungen `retryable` und `not_executed`: Der Aufrufer darf es erneut versuchen, auch wenn die Prozedur nicht idempotent ist.

**Frage:** Warum darf die Sitzung nicht einfach aufhören zu lesen, solange sie selbst auf Antworten wartet?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Gegendruck“, „Ablehnungen mit Budget“. Kapitel 9 „Kontext und Peer: Aufrufe in beide Richtungen“. Kapitel 10 „Streams“: „Ein Fenster für das Schreiben“. Kapitel 16 „Entscheidungen und Funde“: E38, E39, E40, E61, E65, F15, F34, F41.*
"""),
    step("src/call.cpp", "bool call_state::retry() noexcept {", "30 · Wiederholen", """
*Antwort zu 29:* Weil sonst Rückrufe verklemmen. Ruft ein Handler am Limit die Gegenseite zurück, wartet er auf eine Antwort, die nur der Leser liefern kann. Hörte der Leser auf, gäbe der Handler seinen Platz nie frei, und der Leser liefe nie wieder an. Darum liest die Sitzung weiter und lehnt ab, was keinen Platz findet. Ablehnen statt Zurückhalten hält den Speicher begrenzt, und weil auch Ablehnungen Speicher kosten, endet die Verbindung, bevor mehr als `max_queued_refusals` ungeschrieben warten.

""" + run("calls beyond max_in_flight are refused while the connection waits for a response") + """

---

**Worauf achten**
- Erneut gesendet wird nur, was ein Client sendet (über einen Peer nie), was nicht abgebrochen wurde und solange `max_attempts` es erlaubt. Voreingestellt ist ein Versuch, also keine Wiederholung.
- Der Fehler muss `retryable` sein, und zusätzlich muss die Prozedur idempotent sein oder der Fehler `not_executed`. Nach `timed_out` wird also nur Idempotentes wiederholt, nach `overloaded` oder `not_connected` alles.
- `add_retrying` scheitert, wenn der Client seit dem Start des Aufrufs geschlossen wurde. Sonst wird der Timer auf die Wartezeit gestellt, und `wait_step` wartet darauf (Station 10).
"""),
    step("src/retry.cpp", "std::chrono::milliseconds retry_policy::wait_after(", "30b · wait_after: Wartezeit mit Zufallsanteil", """
`wait_after` verdoppelt die Wartezeit ab `retry_delay` bis `max_retry_delay`, ohne Überlauf, und kürzt sie um einen Zufallsanteil von bis zur Hälfte. So versuchen es Clients, die zur selben Zeit scheiterten, nicht alle zur selben Zeit wieder. Der Zufallsgenerator darüber ist `thread_local`: Jeder Thread hat seinen eigenen und braucht keine Sperre.

**Frage:** Warum wird ein nicht idempotenter Aufruf nach `timed_out` nicht erneut gesendet, nach `overloaded` aber schon?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 13 „Fehler“. Kapitel 14 „C++-Techniken“: „`thread_local` statt Lock“. Kapitel 16 „Entscheidungen und Funde“: E47, E48, E56.*
"""),
    step("src/client.cpp", "void client_impl::replace_session(", "31 · Wiederverbinden: replace_session", """
*Antwort zu 30:* `timed_out` sagt nur, dass die Antwort nicht rechtzeitig kam. Die Gegenseite kann den Aufruf ausgeführt haben, und ein zweiter Lauf wirkte dann doppelt. `overloaded` heißt dagegen, dass die Gegenseite den Aufruf abgelehnt hat, bevor er lief: Der Fehler gehört zu `not_executed`, und erneutes Senden ist für jede Prozedur sicher. Der erste Test prüft den ersten Fall, der zweite den zweiten, mit `not_connected`, das wie `overloaded` zu `not_executed` gehört:

""" + run("calls that are not idempotent are not sent again after a timeout") + """

""" + run("calls that the other side did not run are sent again, even if not idempotent") + """

---

**Worauf achten**
- Jede neue Verbindung geht durch `replace_session`: Es beendet ein laufendes Wiederverbinden, schließt die alte Sitzung, deren wartende Aufrufe dann scheitern, und startet `run` für die neue.
- Endet `run`, prüft der Completion Handler zwei Dinge: ob es ein Ziel gibt, also `reconnect` eingeschaltet ist und die Verbindung aus `async_connect` stammt, nicht aus `attach`, und ob `generation_` noch dieselbe ist. Dann startet er `reconnect`.
"""),
    step("src/client.cpp", "boost::asio::awaitable<void> client_impl::reconnect(", "31b · reconnect", """
**Worauf achten**
- `reconnect` wartet vor jedem Versuch, mit derselben Verdopplung und demselben Zufallsanteil wie beim Wiederholen. Dann verbindet es neu, bei Host und Dienst mit neuer Namensauflösung, und übergibt die Verbindung an `replace_session`.
- In der Zwischenzeit scheitern Aufrufe mit `not_connected`. Der Fehler ist `retryable` und `not_executed`, und mit `max_attempts` warten Aufrufe die Lücke ab.

""" + run("idempotent calls are sent again over the new connection") + """

**Frage:** Wozu dient `generation_`, wenn `stop_reconnecting` doch ohnehin einen Abbruch auslöst?

*Im Handbuch: Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 16 „Entscheidungen und Funde“: E49. Kapitel 17 „Grenzen und Ausblick“: „Wiederverbinden nur über `async_connect`“.*
"""),
    step("src/client.cpp", "void client_impl::close() {", "32 · Den Client schließen", """
*Antwort zu 31:* Der Abbruch erreicht nur ein Warten, das gerade läuft. Ist die neue Verbindung schon aufgebaut, wenn er kommt, hat `open()` nichts mehr abzubrechen, so steht es im Kommentar. Und der Completion Handler einer alten Sitzung kann laufen, nachdem der Client längst geschlossen wurde oder eine andere Verbindung bekam. `generation_` zählt jede solche Änderung. Wer sich die Generation gemerkt hat, erkennt am Vergleich, ob er noch zum aktuellen Stand gehört, und hört sonst still auf.

---

**Worauf achten**
- `close` darf von jedem Thread kommen und schickt seine Arbeit mit `dispatch` auf den Strand. Das Lambda hält `client_impl` mit `shared_from_this()` am Leben, bis es gelaufen ist.
- Es beendet das Wiederverbinden, zählt `closes_` hoch, damit kein Aufruf, der vorher begann, erneut gesendet wird, und beendet die Wartezeiten der Aufrufe, die auf ein erneutes Senden warten. Dann schließt es die Sitzung.
- Der Destruktor des `client` (darunter) schließt nur. Destruktoren dürfen nicht werfen, der leere `catch` ist begründet und für clang-tidy markiert.
"""),
    step("src/session.cpp", "void session::fail_pending_calls(", "32b · fail_pending_calls", """
Die Leseschleife der Sitzung bemerkt das Schließen, und `fail_pending_calls` lässt alle wartenden Aufrufe mit dem Grund scheitern. Es nimmt die Tabelle dafür zuerst ganz heraus: Es kommt keine Antwort mehr, jede msgid ist frei, und die Streams darin leben, bis alle ihr Ende gesehen haben.

**Frage:** Der Nutzer zerstört den `client`, während ein Aufruf wartet. Welche Objekte leben noch, wer hält sie, und wie endet der Aufruf?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Das Ende einer Verbindung“. Kapitel 7 „Der Client und seine Aufrufe“. Kapitel 11 „Nebenläufigkeit“. Kapitel 12 „Lebensdauer und Speicher“. Kapitel 14 „C++-Techniken“: „`enable_shared_from_this`“.*
"""),
    step("src/server.cpp", "static boost::asio::awaitable<void> stop_gracefully(", "33 · Den Server stoppen", """
*Antwort zu 32:* Der Zustand des Aufrufs, `call_state`, lebt in der Operation. Sein `call_request` hält `client_impl` über das Ziel am Leben, und während des Versuchs hält er über `session_` auch die Sitzung. Die Sitzung halten außerdem ihr `run` (`self`) und, bis `close` ihn zurücksetzt, `client_impl::session_`. Die Verbindung gehört der Sitzung. Der Destruktor hat `close()` per `dispatch` geschickt. Die Leseschleife bemerkt das Schließen, und `fail_pending_calls` lässt den Aufruf mit `operation_aborted` scheitern. `retry()` sendet ihn nicht erneut, denn `operation_aborted` ist nicht `retryable`. Ist der Handler aufgerufen und die Operation zerstört, hält der Aufruf nichts mehr fest.

---

`stop()` (darüber) schließt den Acceptor und alle Verbindungen sofort, jede auf ihrem Strand. `async_stop()` lässt sie auslaufen.

**Worauf achten**
- `async_stop` startet diese Coroutine auf dem Strand des Servers, mit dem Completion Token des Aufrufers. Sie schließt den Acceptor und lässt jede Sitzung auf deren Strand auslaufen.
- `throw_if_cancelled(false)`: Die Coroutine prüft einen Abbruch selbst, denn wenn er kommt, muss sie die Verbindungen noch schließen. Dann ruft sie `stop()` und endet mit `operation_aborted`.
"""),
    step("src/session.cpp", "void session::drain() {", "33b · drain: auslaufen lassen", """
Eine Sitzung, die ausläuft, lehnt neue Anfragen mit `shutting_down` ab, lässt laufende Aufrufe fertig werden und wartet in `watch_drain`, bis keiner mehr in Bearbeitung ist. Weil ein Aufruf seinen Platz bis zum Schreiben der Antwort hält, sind dann alle Antworten draußen.
"""),
    step("src/connection.cpp", "void connection::close_when_written() {", "33c · close_when_written", """
`close_when_written` schreibt, was noch in der Queue steht, etwa Ablehnungen, und schließt erst danach.

**Frage:** Warum kann `async_stop` beliebig lange warten, und was tut man dann?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Auslaufen“. Kapitel 8 „Der Server“. Kapitel 16 „Entscheidungen und Funde“: E43, E51.*
"""),
    step("include/remote/error.h", "enum class error {", "34 · Fehlercodes und Bedingungen", """
*Antwort zu 33:* Eine Gegenseite, die ihre Antworten nicht liest, hält ihre Verbindung offen: Die Antworten stauen sich, ihre Plätze bleiben belegt, die Zahl der Aufrufe in Bearbeitung erreicht nie null, und `watch_drain` wartet weiter. Man bricht `async_stop` dann ab, etwa mit einem Timer und `operator||`. Die Coroutine schließt die übrigen Verbindungen sofort wie `stop()` und endet mit `operation_aborted`.

""" + run("cancelling a graceful stop closes the connections right away") + """

---

**Worauf achten**
- `error` ist ein gewöhnliches `enum class`. Die Spezialisierung von `is_error_code_enum` erlaubt die implizite Umwandlung in `boost::system::error_code`, `make_error_code` findet Boost per ADL im Namensraum `remote`.
- `condition` (darunter) fasst Fehler zusammen, die dieselbe Reaktion verlangen.
"""),
    step("src/error.cpp", "bool equivalent(const boost::system::error_code &code, int value) const noexcept override {", "34b · equivalent: Bedingungen für jeden Code", """
**Worauf achten**
- `equivalent` entscheidet für Codes **jeder** Kategorie, ob sie zu einer Bedingung gehören: für die von `remote` ebenso wie für `eof` oder `connection_reset` von Asio. So gilt `ec == remote::condition::retryable`, woher `ec` auch kommt.
- `default_error_condition` (weiter oben) macht Codes mit portablem Gegenstück vergleichbar: `remote::error::timed_out == boost::system::errc::timed_out`.
- Beide Kategorien sind funktionslokale `static`s: thread-sicher initialisiert, eine Instanz für das ganze Programm. Fehlercodes werden über die Adresse der Kategorie verglichen.

**Frage:** Ein Aufruf scheitert mit `boost::asio::error::connection_reset`. Wie erfährt der Aufrufer, ob er ihn erneut senden darf?

*Im Handbuch: Kapitel 13 „Fehler“. Kapitel 14 „C++-Techniken“: „`error_category`, ADL und Fehlerbedingungen“, „`std::formatter` spezialisieren“. Kapitel 16 „Entscheidungen und Funde“: E60.*
"""),

    # ---------------------------------------------------------------- Etappe VI
    step("tests/test_client_server.cpp", "// Calls the client back from a server handler.", "35 · Kontext und Peer", """
*Antwort zu 34:* Er vergleicht den Code mit den Bedingungen. `connection_reset` ist `retryable`, aber nicht `not_executed`: Die Verbindung brach, vielleicht nachdem die Gegenseite den Aufruf ausgeführt hatte. Erneut senden darf er also nur, wenn die Prozedur idempotent ist. Genau diese Prüfung macht `retry()` (Station 30), und ein Test prüft die Zuordnung:

""" + run("transient failures are retryable, wherever they come from") + """

---

**Etappe VI: Erweiterungen.** Was `remote` über einen einfachen Aufruf hinaus kann: Handler, die ihren Aufruf kennen und zurückrufen, Streams, Introspektion, beliebige Byteströme, und die Werkzeuge, mit denen all das geprüft wird.

Aus den Tests: eine Coroutine, die ein Handler des Servers zurückgibt (`return greet_caller(ctx.peer());`). Sie ruft den Client zurück, der den Server gerufen hat. Den Peer nimmt sie per Wert, denn sie lebt länger als der Aufruf des Handlers, der sie erzeugt.
"""),
    step("src/context.cpp", "remote::peer context::peer() const {", "35b · context::peer", """
Ein Handler, der `remote::context &` als ersten Parameter nimmt, erfährt über den Kontext, welche Methode gerufen wurde, ob es eine Benachrichtigung ist und ob der Aufruf abgebrochen wurde. Und er bekommt den `peer`, die andere Seite der Verbindung.
"""),
    step("include/remote/peer.h", "/// The other side of a connection, as a handler sees it", "35c · peer: die andere Seite", """
Ein `peer` besteht aus einem `weak_ptr` auf die Sitzung und ihrem Strand. Er hält die Verbindung nicht am Leben. Ist sie zu, scheitern Aufrufe mit `not_connected`, weil `session_of` (in `src/call.cpp`) den `weak_ptr` nicht mehr sperren kann.
"""),
    step("include/remote/peer.h", "auto peer::async_call(invocation<Result> call, Token &&token) const {", "35d · peer::async_call", """
**Worauf achten**
- `peer::async_call` benutzt dieselbe Operation wie der Client, nur mit einem anderen Ziel. Wiederholt wird über einen Peer nie: Seine Verbindung kommt nicht wieder.
- Ein Handler darf nicht blockierend auf einen solchen Aufruf warten, etwa mit einem Future: Die Antwort käme auf dem Strand an, den der blockierte Handler hält.

**Frage:** Warum hält ein `peer` die Sitzung nur als `weak_ptr`?

*Im Handbuch: Kapitel 9 „Kontext und Peer: Aufrufe in beide Richtungen“. Kapitel 14 „C++-Techniken“: „`weak_ptr` für Rückverweise“. Kapitel 16 „Entscheidungen und Funde“: E30, E42.*
"""),
    step("include/remote/generator.h", "std::optional<T> next() {", "36 · Streams: der Generator", """
*Antwort zu 35:* Ein Handler darf einen Peer behalten, etwa in einer Liste von Abonnenten, und das beliebig lange. Ein `shared_ptr` hielte die Sitzung einer längst geschlossenen Verbindung mit ihren Puffern am Leben, und er könnte einen Zyklus bilden: Sitzung, Handler-Tabelle, Zustand eines Handlers, Peer, Sitzung. Mit dem `weak_ptr` merkt der Peer einfach, dass die Verbindung weg ist, und Aufrufe scheitern mit `not_connected`.

""" + run("calls through a peer fail once its connection is closed") + """

---

Eine Prozedur, die einen Stream liefert, deklariert `remote::stream<T>` als Ergebnis, etwa `procedure<"count", remote::stream<int>(int)>`. Ihr Handler gibt einen `remote::generator<T>` zurück, eine Coroutine, die ihre Elemente mit `co_yield` liefert. Die Sitzung zieht sie mit `next()` einzeln heraus.

Ein Generator ist lazy: Sein Rumpf läuft erst, wenn `next()` nach einem Element fragt, und nach jedem `co_yield` hält er an. `co_await` ist in ihm verboten (`await_transform` ist gelöscht). Er läuft Schritt für Schritt auf dem Strand oder auf dem Executor, den `add_procedure` bekam.
"""),
    step("include/remote/detail/handler.h", "boost::asio::awaitable<msgpack::sbuffer> send_items(", "36b · send_items: die schreibende Seite", """
**Worauf achten**
- `send_items` holt ein Element, packt es, wartet auf Kredit und schickt es als `remote.item`. Dann das nächste. Der Generator läuft also höchstens ein Element vor dem, wofür der Leser Platz hat.
- Die Antwort beendet den Stream: `nil` nach dem letzten Element, oder ein Fehler, wenn der Generator wirft. Gibt der Leser auf, wird der Generator dort zerstört, wo er zuletzt anhielt.
"""),
    step("src/session.cpp", "boost::asio::awaitable<void> wait_for_credit(context *ctx) {", "36c · wait_for_credit", """
`wait_for_credit` nimmt ein Element Kredit oder wartet auf mehr. Es wartet auch, solange `stream_window` Elemente des Streams ungeschrieben sind, das Fenster dieser Seite, denn ob die Gegenseite liest, sagt ihr Kredit nicht (F41). Hat der Leser aufgegeben, endet das Warten mit `operation_aborted`, auch wenn noch Kredit übrig wäre.
"""),
    step("src/session.cpp", "void send_item(context *ctx, msgpack::sbuffer item) {", "36d · send_item: ungeschriebene Elemente zählen", """
`send_item` gibt jedem Element eine Kopie eines Tokens in `keep_alive` mit, und `use_count()` zählt so die ungeschriebenen Elemente. Gibt die Verbindung das letzte frei, weckt der Deleter den Stream. Er erreicht den Aufruf über einen `weak_ptr` aus `weak_from_this()`, deshalb erbt `incoming_call` von `enable_shared_from_this`. Die Nachrichten-ID taugt dafür nicht, denn die kann eine zweite Anfrage wiederverwenden.

**Frage:** Warum fragt `send_items` den Generator nach dem nächsten Element, **bevor** es auf Kredit wartet?

*Im Handbuch: Kapitel 10 „Streams“: „Die schreibende Seite“, „Ein Fenster für das Schreiben“. Kapitel 14 „C++-Techniken“: „Ein eigener Promise-Typ: `generator`“. Kapitel 16 „Entscheidungen und Funde“: E54, E65, F41. Kapitel 17 „Grenzen und Ausblick“: „Generatoren können nicht warten“.*
"""),
    step("src/session.cpp", "void session::start_stream(", "37 · Streams: die lesende Seite", """
*Antwort zu 36:* Damit der Stream so früh wie möglich endet oder scheitert. Ist der Generator fertig oder wirft er, geht die Antwort sofort hinaus, auch wenn der Leser gerade keinen Platz für ein Element hat: Für die Antwort braucht es keinen Kredit. Andersherum hinge der Stream am Kredit, obwohl gar kein Element mehr kommt. Der Kommentar über `send_items` nennt genau das.

---

Der Leser öffnet einen Stream mit `client.open(…)` oder `peer.open(…)`. `stream_state::begin` (in `src/stream.cpp`) übergibt ihn der Sitzung.

Die Anfrage und der erste Kredit, `remote.credit` über `stream_window` Elemente, gehen im selben Puffer hinaus: beide oder keiner. Gingen sie getrennt und scheiterte der zweite Teil, wäre die Anfrage schon draußen, ihre msgid aber wieder frei.
"""),
    step("src/session.cpp", "void session::grant_credit(", "37b · grant_credit: Kredit nachschießen", """
`outstanding` zählt, wie viele Elemente die Gegenseite noch schicken darf, `consumed`, wie viele der Leser seit dem letzten Kredit genommen hat. Nachschub gibt es gebündelt, sobald das halbe Fenster genommen ist, damit nicht jedes Element eine eigene Nachricht kostet.
"""),
    step("src/session.cpp", "if (buffer.outstanding == 0) {", "37c · Mehr Elemente als erlaubt", """
Kommen mehr Elemente als erlaubt, scheitert der Stream mit `protocol_error`, und die Gegenseite bekommt `remote.cancel`. Die Antwort kommt trotzdem und gibt die msgid frei.
"""),
    step("include/remote/stream.h", "auto async_next(Token &&token = {}) {", "37d · stream::async_next", """
`async_next` ist wie `async_call` aus den Bausteinen von `strand_op.h` gebaut: Es beginnt auf dem Thread, der es aufruft, wartet auf dem Strand und kehrt auf dem Executor des Handlers zurück. `poll` (in `src/stream.cpp`) nimmt ein Element und ruft `grant_credit`.

**Frage:** Warum regelt `remote` den Fluss eines Streams mit Kredit, statt einfach den Gegendruck von TCP wirken zu lassen?

*Im Handbuch: Kapitel 6 „Die Sitzung“: „Streams in der Sitzung“. Kapitel 10 „Streams“. Kapitel 16 „Entscheidungen und Funde“: E52, E53, E55. Kapitel 17 „Grenzen und Ausblick“: „Streams nur in eine Richtung“.*
"""),
    step("include/remote/introspection.h", "/// Lists the procedures that the other side serves", "38 · Introspektion", """
*Antwort zu 37:* Weil sich ein Stream die Verbindung mit allen anderen Aufrufen teilt. Hörte der Leser auf zu lesen, um einen Stream zu bremsen, stünden auch alle Antworten und Anfragen dahinter, und die Antwort, die den Stream beendet, käme nicht mehr an. Kredit bremst jeden Stream einzeln: Die schreibende Seite schickt nur so viele Elemente, wie der Leser Platz hat, und die Verbindung bleibt frei. Deshalb liest eine Sitzung, die für einen Stream auf Kredit wartet, auch am Limit der Aufrufe weiter (Station 29):

""" + run("streams go on while the other side is at its limit of calls") + """

---

`remote.procedures` ist eine gewöhnliche Prozedur. Jeder Client und jeder Server bedient sie, ohne dass man darum bitten muss: Ein Client fragt seinen Server, ein Server einen Client über dessen Peer.
"""),
    step("src/introspection.cpp", "void add_builtin_handlers(handler_table &handlers) {", "38b · add_builtin_handlers", """
**Worauf achten**
- `add_builtin_handlers` läuft, wenn eine Seite ihre eigenen Handler beisammen hat: beim Server in `start()`, beim Client vor der ersten Verbindung (`freeze_handlers`). Die Namen werden einmal gesammelt und sortiert, der Handler gibt eine Kopie zurück.
- Registriert wird über `make_handler`, denselben Weg wie für die Prozeduren der Nutzer.
"""),
    step("include/remote/procedure.h", "constexpr bool reserved_name(", "38c · Reservierte Namen", """
Namen, die mit `remote.` beginnen, gehören der Bibliothek. `add_procedure` schließt sie mit einem Constraint aus, ein solcher Aufruf kompiliert nicht.

**Ausprobieren:** Starte den Server des Beispiels im Hintergrund und frage ihn nach seinen Prozeduren. Er nennt `kv.erase`, `kv.get`, `kv.keys`, `kv.put` und `remote.procedures`. Der letzte Befehl beendet den Server wieder.

>> ./build/Debug/examples/kv_server 7070 &

>> ./build/Debug/examples/kv_client localhost 7070 procedures

>> kill $!

**Frage:** Warum ist ein reservierter Präfix nötig, und warum prüft ihn ein Constraint statt eines `static_assert`?

*Im Handbuch: Kapitel 4 „Das Protokoll“. Kapitel 8 „Der Server“. Kapitel 14 „C++-Techniken“: „Bedingung oder `static_assert`“. Kapitel 16 „Entscheidungen und Funde“: E31, E34, F33. Kapitel 17 „Grenzen und Ausblick“: „Introspektion nennt nur Namen“.*
"""),
    step("include/remote/transport.h", "/// Holds for a connected byte stream that remote can send messages over", "39 · async_stream: was ein Strom können muss", """
*Antwort zu 38:* Unter `remote.` laufen die eigenen Nachrichten der Bibliothek: `remote.cancel`, `remote.credit` und `remote.item` behandelt die Sitzung selbst, bevor sie in der Handler-Tabelle sucht, und `remote.procedures` trägt die Bibliothek selbst ein. Eine Prozedur des Nutzers unter einem solchen Namen würde nie gerufen oder stieße mit der Bibliothek zusammen. Ein Constraint nimmt die Überladung aus der Auswahl, statt in ihrem Rumpf zu scheitern. So kann ein Test mit einem Concept prüfen, dass der Aufruf nicht kompiliert, wie `tests/test_procedure.cpp` es tut.

---

Das Concept `async_stream` beschreibt, was `remote` von einem Bytestrom braucht: lesen und schreiben wie bei Asio, verschieben, schließen, direkt oder über die Schicht darunter. TCP, Unix-Sockets, TLS nach dem Handshake und die Pipe erfüllen es.
"""),
    step("include/remote/detail/any_stream.h", "/// Any stream that satisfies async_stream, behind one type.", "39b · any_stream: ein Typ für alle Ströme", """
`any_stream` hält einen TCP-Socket direkt. Jeden anderen Strom löscht es zur Laufzeit hinter einer virtuellen Schnittstelle, damit der Code der Verbindung einmal in der Bibliothek übersetzt wird, statt in jedem Programm für jeden Stromtyp.
"""),
    step("include/remote/detail/any_stream.h", "void start(Handler handler, Start start_operation) {", "39c · start: Ausnahmen beim Starten", """
Beide Wege starten ihre Operationen über `start`. Wirft dabei etwas, bevor jemand den Handler übernommen hat, etwa `bad_alloc` beim Anlegen der Operation, schließt `start` sie mit dem Fehlercode der Ausnahme ab; ob der Handler übernommen ist, verrät der erste Move des `watched_handler`. Auf dem gelöschten Weg fängt das Modell, was der Strom wirft, und tut dasselbe, solange es den Handler noch hat. Bei `co_await` entstünde die Ausnahme außerhalb des Rumpfs der Coroutine und verließe `run()` des `io_context` (F42).
"""),
    step("include/remote/detail/any_stream.h", "void async_write_some(const buffer_list &buffers, handler_type handler) override {", "39d · Viele Puffer durch eine virtuelle Funktion", """
Auf dem gelöschten Weg kommen die Puffer in eine Liste fester Größe: bis zu 64, so viele, wie `async_write` einem Schreibvorgang übergibt. Sind es höchstens acht, gibt das Modell eine kleine Liste weiter, die in Asios wiederverwendete Speicherblöcke passt.
"""),
    step("src/pipe.cpp", "// Destroys the operations that wait on the pipes of an execution context", "39e · Die In-Memory-Pipe", """
Die Pipe aus `make_pipe` (`pipe_stream` in `include/remote/pipe.h`) erfüllt das Concept ebenfalls. Für sie gibt es diesen Dienst des Execution Context: Eine Pipe hält ihre wartenden Operationen selbst, und eine Operation kann den Strom besitzen, auf den sie wartet, wie der Leser einer Verbindung. Ohne den Dienst hielten sich beide gegenseitig am Leben, wenn der Kontext verschwindet.

**Frage:** Warum hält `any_stream` einen TCP-Socket direkt, statt ihn wie jeden anderen Strom hinter die virtuelle Schnittstelle zu legen?

*Im Handbuch: Kapitel 5 „Die Verbindung“: „Was ein Strom können muss“, „Ein Typ für alle Ströme“, „Viele Puffer durch eine virtuelle Funktion“, „Ausnahmen beim Starten einer Operation“, „Die In-Memory-Pipe“. Kapitel 14 „C++-Techniken“: „`any_stream`: Laufzeit-Polymorphie mit Abkürzung“. Kapitel 16 „Entscheidungen und Funde“: E35, E36, E64, F20, F42.*
"""),
    step("tests/test_client_server.cpp", "T run(asio::awaitable<T> task) {", "40 · Die Tests als Werkzeug", """
*Antwort zu 39:* Weil TCP der häufige Fall ist und die Typlöschung etwas kostet: einen indirekten Aufruf und einen typgelöschten Completion Handler mit typgelöschtem Executor für jedes Lesen und Schreiben. Das sind etwa fünf Prozent des Durchsatzes kleiner Aufrufe (Commit be8a0a7). TCP zahlt das nicht, die selteneren Ströme schon.

---

Fast jeder Test läuft über diese Hilfsfunktion. Sie startet eine Coroutine auf dem `io_context` des Fixtures, betreibt ihn auf dem Thread des Tests, bis die Coroutine fertig ist, und gibt das Ergebnis zurück oder wirft die Ausnahme. Nach zehn Sekunden bricht sie ab, damit ein Fehler den Testlauf nicht aufhängt.

**Worauf achten**
- Die Tests laufen auch unter AddressSanitizer, UndefinedBehaviorSanitizer und ThreadSanitizer. In diesen Builds ist Asios Wiederverwendung kleiner Speicherblöcke abgeschaltet, damit ein Zugriff auf freigegebenen Speicher auffällt.
- Was zur Übersetzungszeit gelten muss, prüfen die Tests mit Concepts und `static_assert`, wie in Station 2.
"""),
    step("tests/test_client_server.cpp", "late responses to cancelled calls are discarded", "40b · Abbruch und späte Antworten", """
Ein Test, der zeigt, wie Abbruch und späte Antworten zusammenspielen.

**Worauf achten**
- `operator||` aus den Awaitable-Operatoren wartet auf das erste von zwei Ereignissen und bricht das andere ab. Der Abbruch erreicht über den Cancellation Slot den `cancellation_forwarder` (Station 9) und von dort den Strand.
- Die Antwort auf den abgebrochenen Aufruf kommt später an, während der zweite Aufruf wartet. Ihr Eintrag steht mit `nullptr` in `calls_`, also wird sie verworfen (Station 25), und erst jetzt wird ihre msgid frei.

""" + run("late responses to cancelled calls are discarded") + """

**Ausprobieren:** Starte alle Tests zum Abbruch auf einmal. Catch2 wählt Tests auch nach anderen Tags aus, etwa `[stream]`, `[retry]` oder `[backpressure]`.

>> ./build/Debug/tests/remote_tests "[cancel]"

**Frage:** Warum betreiben die Tests den `io_context` auf dem Test-Thread selbst, statt ihn in einem Hintergrund-Thread laufen zu lassen?

*Im Handbuch: Kapitel 15 „Build, Tests und Werkzeuge“: „Die Teststrategie“, „Die Fixture“, „Prüfungen zur Übersetzungszeit“, „Sanitizer“. Kapitel 16 „Entscheidungen und Funde“: E57, F29.*
"""),
    step("fuzz/fuzz_receive.cpp", "// libFuzzer harness for connection::receive()", "41 · Die Fuzzer", """
*Antwort zu 40:* So ist der Ablauf deterministisch und einfach zu debuggen. Es gibt genau einen Thread, und `run()` kehrt erst zurück, wenn das Ergebnis da ist. Fixture, Client und Server gehören dem Test-Thread. Mehrere Threads testen eigene Tests gezielt, etwa dieser:

""" + run("blocking calls can be made from many threads") + """

---

Zwei Harnesses für libFuzzer füttern den Code, der liest, was die Gegenseite schickt, mit zufälligen Bytes: `fuzz_parse_message` zerlegt einen msgpack-Wert als Nachricht, `fuzz_receive` schickt die Bytes durch eine Pipe an eine echte Verbindung und zerlegt, was sie empfängt.
"""),
    step("fuzz/fuzz_receive.cpp", "int LLVMFuzzerTestOneInput(", "41b · Eine Eingabe, eine Szene", """
**Worauf achten**
- Die ersten zwei Bytes bauen die Szene: wie viele Bytes ein Lesevorgang höchstens bekommt, und welche Grenzen gelten. So sieht der Unpacker Nachrichten an jeder Stelle zerschnitten.
- Ein Fund ist jede Ausnahme, die `receive()` nicht verspricht, alles, was ASan und UBSan melden, und eine Allokation über dem Limit von libFuzzer: ein paar Bytes, die Gigabytes reservieren lassen, wie der Fehler, den 0.3.0 behob.
- Die Seeds in `fuzz/corpus` schreibt `fuzz/seeds.py`, ein Wörterbuch (`fuzz/msgpack_rpc.dict`) kennt die Bausteine von msgpack-rpc. Als Test fuzzt jeder Harness `REMOTE_FUZZ_SECONDS` lang, in der CI eine Minute.

**Ausprobieren:** Mit dem Fuzzing-Build aus der README. Neue Eingaben, die neuen Code erreichen, landen im ersten Verzeichnis, dem Korpus im Build-Verzeichnis.

>> ./build/fuzz/fuzz/fuzz_receive -dict=fuzz/msgpack_rpc.dict build/fuzz/fuzz/corpus/receive fuzz/corpus/receive

**Frage:** Warum setzt `fuzz_receive` die Kapazität der Pipe aus dem ersten Byte der Eingabe, statt die Bytes einfach auf einmal zu liefern?

*Im Handbuch: Kapitel 15 „Build, Tests und Werkzeuge“: „Fuzzing“. Kapitel 16 „Entscheidungen und Funde“: E58, F1.*
"""),
    text_step("Prüfe dich selbst", """
*Antwort zu 41:* Weil `receive()` gerade da schwierig ist, wo eine Nachricht über mehrere Lesevorgänge verteilt ankommt: Bytes zählen über Lesevorgänge hinweg, `pending` für zurückgehaltene Nutzlast, Grenzen mitten im Kopf eines Arrays. Eine Pipe mit 1 bis 256 Bytes Kapazität schneidet die Eingabe an jeder Stelle. Weil der Schnitt aus der Eingabe selbst kommt, kann libFuzzer ihn variieren, einen Fund verkleinern und genau wiederholen. Ein Socket würde zufällig schneiden und nicht wiederholbar.

---

# Prüfe dich selbst

Wer die Tour durch hat, sollte diese Aufgaben ohne Blick in den Code lösen können:

1. **Der Weg eines Aufrufs.** Erkläre `co_await client.async_call(add(1, 2), asio::use_awaitable)` von der Deklaration bis zum Ergebnis. Sage an jeder Stelle, wo der Code läuft (Thread des Aufrufers, Strand der Verbindung, Executor des Completion Handlers) und wem die Daten gehören. Was ändert sich mit einem Callback statt `use_awaitable`?
2. **Die Zuordnung.** Wie findet eine Antwort ihren Aufruf? Was passiert mit einer Antwort, auf die niemand mehr wartet, und warum bleibt ihre msgid bis dahin belegt?
3. **Aufwachen.** Antwort, Frist, Abbruch, Verbindungsende, Ende der Wartezeit vor einem erneuten Senden: Wie unterscheidet `end_wait` sie, und warum entscheidet `done` und nicht der Fehlercode?
4. **Nebenläufigkeit.** Was läuft auf dem Thread, der einen Aufruf startet, was auf dem Strand einer Verbindung, was auf dem Executor des Completion Handlers, was auf einem Executor für synchrone Handler? Warum wird ein Abbruch weitergeleitet und gezählt? Welche Mutexe gibt es, und was schützen sie?
5. **Lebensdauer.** Wer hält `client_impl`, `session`, `connection`, `call_state` und `incoming_call` am Leben? Warum ist ein `peer` schwach, und warum überlebt der Platz eines Aufrufs seinen Handler?
6. **Typen.** Wie kommt ein Handler beliebigen Typs in eine `unique_function`? Wo prüft der Compiler, dass Aufrufer und Handler zusammenpassen, und wo kann es trotzdem zur Laufzeit scheitern?
7. **Robustheit.** Welche Grenzen schützen eine Seite vor einer bösartigen oder zu schnellen Gegenseite (Größe, Elemente, Tiefe, Aufrufe in Bearbeitung, Kredit), und wo greift jede? Wie prüfen die Fuzzer sie?
8. **Wiederholen.** Wann wird ein Aufruf erneut gesendet, wie lange wird vorher gewartet, und was passiert in der Zwischenzeit, wenn der Client neu verbindet?
9. **Entscheidungen.** Nenne drei Entscheidungen aus Kapitel 16 des Handbuchs mit ihrer Begründung und der Alternative, die verworfen wurde.
"""),
]

tour = {
    "$schema": "https://aka.ms/codetour-schema",
    "title": "remote: Geführte Tour durch den Code",
    "description": "Ein Aufruf add(1, 2) von der Deklaration bis zum Ergebnis, in 41 Stationen. Begleitet docs/tour/tour.typ und das Systemhandbuch.",
    "isPrimary": True,
    "steps": steps,
}

out = ROOT / ".tours" / "remote.tour"
out.parent.mkdir(exist_ok=True)
out.write_text(json.dumps(tour, ensure_ascii=False, indent=2) + "\n")
print(f"{out}: {len(steps)} steps")
