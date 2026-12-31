#import "../../vorlage.typ": *

// Number of lines of a file of the repository, read when the handbook is compiled.
#let zeilenzahl(pfad) = read("/" + pfad).matches("\n").len()

= Das Protokoll <kap-protokoll>

Die Protokollschicht übersetzt zwischen msgpack-Objekten und den drei Nachrichten von msgpack-rpc. Sie liegt in `detail/protocol.h` und `protocol.cpp`, zusammen #(zeilenzahl("include/remote/detail/protocol.h") + zeilenzahl("src/protocol.cpp")) Zeilen, und hat keinen Zustand: nur freie Funktionen, die Nachrichten zerlegen, Köpfe packen und Fehlerobjekte deuten. Seit 0.4.0 kennt sie außerdem die Erweiterungen, die `remote` auf msgpack-rpc setzt, ohne das Format zu verlassen: drei Benachrichtigungen für den Abbruch und für Streams und eine eingebaute Prozedur für die Introspektion.

Das Kapitel zeigt zuerst, wie Nachrichten auf der Leitung aussehen, dann den Code, der sie zerlegt und packt, die Fehlerobjekte, die Erweiterungen und zuletzt, was das alles für andere Implementierungen von msgpack-rpc bedeutet. Wer die Nachrichten sendet und empfängt, beschreiben @kap-verbindung und @kap-sitzung.

== Ein Aufruf Byte für Byte <kap-protokoll-bytes>

Der Aufruf `add(1, 2)` mit der Nachrichten-ID 7 erzeugt diese zehn Bytes:

#figure(
  bytes(
    ("94", [Array, 4]),
    ("00", [Typ: Anfrage]),
    ("07", [msgid 7]),
    ("a3 61 64 64", [str `"add"`]),
    ("92 01 02", [params `[1, 2]`], farbe.api),
  ),
  kind: image,
  caption: [Die Anfrage `[0, 7, "add", [1, 2]]`. Violett ist der Teil, den `procedure::operator()` schon beim Binden serialisiert hat; er geht als eigener Puffer hinter dem Kopf hinaus (@kap-protokoll-packen).],
) <abb-bytes-anfrage>

Die Antwort ist fünf Bytes lang:

#figure(
  bytes(
    ("94", [Array, 4]),
    ("01", [Typ: Antwort]),
    ("07", [msgid 7]),
    ("c0", [error: `nil`]),
    ("03", [result 3], farbe.server),
  ),
  kind: image,
  caption: [Die Antwort `[1, 7, nil, 3]`. Grün ist der Teil, den die Typlöschung aus dem Rückgabewert des Handlers serialisiert hat.],
) <abb-bytes-antwort>

Ruft eine Seite eine Prozedur auf, die die andere Seite nicht kennt, kommt eine Fehlerantwort. Das Fehlerobjekt ist ein Array aus Code und Meldung:

#figure(
  bytes(
    ("94", [Array, 4]),
    ("01", [Antwort]),
    ("07", [msgid 7]),
    ("92", [Array, 2], farbe.fehler),
    ("04", [Code 4], farbe.fehler),
    ("b7 75 6e …", [str, 23 Bytes], farbe.fehler),
    ("c0", [result: `nil`]),
  ),
  kind: image,
  caption: [Die Fehlerantwort `[1, 7, [4, "unknown procedure 'foo'"], nil]`. Code 4 ist `remote::error::unknown_procedure`.],
) <abb-bytes-fehler>

Eine Benachrichtigung hat keine ID: `notify(log_event("started"))` wird zu `[2, "log_event", ["started"]]`. Die Nachrichten-ID wählt die Seite, die fragt; sie muss nur unter den Aufrufen eindeutig sein, auf deren Antwort diese Seite noch wartet. Wie die Sitzung sie vergibt und warum sie eine ID erst wieder vergibt, wenn auch die späte Antwort eines aufgegebenen Aufrufs da ist, steht in @kap-sitzung-ausgehend.

== Nachrichten zerlegen <kap-protokoll-zerlegen>

Was die Verbindung liefert, ist ein beliebiges msgpack-Objekt. `parse_message` prüft, ob es eine gültige Nachricht ist, und macht daraus einen von drei Typen:

#auszug("include/remote/detail/protocol.h", "// The msgpack::object and std::string_view members refer", bis: "using message = std::variant<request, response, notification>;")

Die drei Strukturen sind bewusst schlicht. Sie kopieren nichts: `params`, `error` und `result` sind `msgpack::object`, also Sichten in die Zone der Nachricht, und `method` ist ein `std::string_view` auf die Bytes des Namens. Diese Bytes liegen in der Zone oder, wenn der Unpacker auf eine Kopie verzichtet hat, im Lesepuffer, den die Zone am Leben hält (@kap-verbindung-referenzen). Damit sind die Strukturen trivial kopierbar und billig, aber nur gültig, solange das `object_handle` der Nachricht lebt. Wer eine Anfrage aufhebt, muss das Handle mit aufheben. Die Sitzung tut genau das: `incoming_call` hält das Handle einer Anfrage, solange ihr Handler läuft (@kap-sitzung-eingehend), und `pending_call` das Handle einer Antwort, bis der Aufrufer ihr Ergebnis umgewandelt hat (@kap-sitzung-ausgehend).

`std::variant` ist hier ein Summentyp: Eine Nachricht ist genau eines von dreien. Seit 0.4.0 nehmen beide Enden einer Verbindung alle drei Arten an, denn auf beiden Enden sitzt dieselbe Klasse `session` (@kap-sitzung). `session::dispatch` fragt mit `std::get_if`, welche Art vorliegt: Antworten gehen an den Aufruf, der auf sie wartet, Anfragen an einen Handler, und Benachrichtigungen an einen Handler oder, wenn ihr Name mit `remote.` beginnt, an die Sitzung selbst (@kap-protokoll-erweiterungen).

#auszug("src/protocol.cpp", "message parse_message(const msgpack::object &obj) {")

Die Prüfungen in einer Tabelle:

#figure(
  table(
    columns: (1fr, auto),
    table.header[Prüfung][Fehlermeldung],
    [Die Nachricht ist ein nicht leeres Array, dessen erstes Element eine Zahl ohne Vorzeichen ist.], [`message is not a msgpack-rpc array`],
    [Anfrage und Antwort haben 4 Elemente, eine Benachrichtigung 3.], [`request must have 4 elements` usw.],
    [Die msgid ist eine Zahl ohne Vorzeichen bis $2^32 - 1$.], [`invalid message id`],
    [Der Methodenname ist ein String.], [`method name is not a string`],
    [Die Parameter sind ein Array.], [`params is not an array`],
    [Der Typ ist 0, 1 oder 2.], [`unknown message type`],
  ),
  caption: [Was `parse_message` prüft. Jede Verletzung wirft `system_error` mit `error::protocol_error`, und die Sitzung schließt die Verbindung.],
)

Was `parse_message` nicht prüft, ist der Inhalt von `params`, `error` und `result`. Ob die Parameter zur Prozedur passen, weiß nur die Seite, die den Handler kennt (@kap-server-typloeschung). Ob das Ergebnis zum erwarteten Typ passt, weiß nur der Aufrufer (@kap-client-ergebnis). Ob die Parameter einer Erweiterung die richtige Form haben, prüfen `parse_cancel`, `parse_credit` und `parse_item`, die bei falscher Form nichts liefern, statt zu werfen (@kap-protokoll-erweiterungen).

Weil diese Funktionen als Erste sehen, was von außen kommt, gibt ein Harness zufällige Bytes in `parse_message`, in die drei `parse_`-Funktionen der Erweiterungen und in `make_exception` (@kap-werkzeuge-fuzzing). Die Zusage, die er prüft: Jede Eingabe endet entweder in einer gültigen Nachricht oder in `protocol_error`, nie in einem Absturz.

=== Der Methodenname ohne Kopie

#auszug("src/protocol.cpp", "// The name is not copied", bis: "    return {obj.via.str.ptr, obj.via.str.size};")

Gesucht wird mit diesem Namen in der Handler-Tabelle einer Seite. Sie steht in `detail/handler.h`:

#auszug("include/remote/detail/handler.h", "struct transparent_string_hash {", bis: "using handler_table =")

#entscheidung(
  [Methodenname als `std::string_view`],
  lage: [Jede Anfrage trägt einen Methodennamen. Die Sitzung braucht ihn nur, um den Handler in der Handler-Tabelle zu suchen, und der Kontext gibt ihn dem Handler mit `context::method()`.],
  optionen: [(a) Den Namen in einen `std::string` kopieren, eine Speicheranforderung pro Anfrage, sobald der Name länger als die Small-String-Optimierung ist. (b) Ein `std::string_view` auf die Bytes der Nachricht und eine Tabelle, die mit `std::string_view` suchen kann.],
  wahl: [(b). `handler_table` hat einen transparenten Hash und `std::equal_to<>`, sodass `find` direkt mit dem `string_view` sucht, ohne einen `std::string` zu bauen (heterogene Suche, C++20). Der Name lebt so lange wie das Handle der Nachricht, und das Handle lebt in `incoming_call`, solange der Aufruf bearbeitet wird.],
  beleg: [#ort("include/remote/detail/handler.h", "struct transparent_string_hash"), #ort("src/session.cpp", "const auto it = self->handlers_->find(call->method);")\; bis Version 0.2.0 war `method` ein `std::string`.],
)

== Nachrichten packen <kap-protokoll-packen>

Gepackt wird in zwei Schritten, an zwei Orten und zu zwei Zeiten. Den ersten Schritt macht die typisierte API, sobald der Aufrufer Argumente bindet: `procedure::operator()` serialisiert sie zu einem msgpack-Array.

#auszug("include/remote/procedure.h", "    invocation<Result> operator()(const Args &... args) const {", markiert: ("pack_array", "(packer.pack(args), ...)"))

`pack_array(sizeof...(Args))` schreibt den Kopf des Arrays, die Faltung `(packer.pack(args), ...)` dann jedes Argument in der Reihenfolge der Parameter. Die Faltung über den Komma-Operator garantiert diese Reihenfolge; bei Funktionsargumenten wäre sie nicht festgelegt. Das Ergebnis ist eine `invocation<Result>`: der Name, die Bytes, ob die Prozedur idempotent ist, und eine optionale Zeitgrenze.

Weil die Parameter von `operator()` als `const Args &...` deklariert sind, gälten für sie die üblichen Umwandlungen von C++, und `add(1.5, 2)` würde die `1.5` still zu `1` machen. Seit 0.4.0 verhindert das eine zweite, gelöschte Überladung:

#auszug("include/remote/procedure.h", "    template<typename... Ts>", zeilen: 3, davor: 2)

Sobald ein Argument verengt würde, passt dieses Template besser als `operator()(const Args &...)`, denn es nimmt jedes Argument mit seinem eigenen Typ, ohne Umwandlung. Weil es gelöscht ist, übersetzt der Aufruf nicht. Das Concept `detail::narrowing` erkennt die Verengung mit der Listeninitialisierung, die verengende Umwandlungen verbietet (@kap-techniken). Der Test #ort("tests/test_procedure.cpp", "static_assert(!callable_with<decltype(add), double, int>);") prüft das zur Übersetzungszeit.

Den zweiten Schritt macht die Sitzung, wenn sie die Nachricht abschickt. Erst dort steht die Nachrichten-ID fest, also packt sie erst dort den Kopf:

#auszug("src/protocol.cpp", "msgpack::sbuffer pack_request_header(")

Der Puffer bekommt gleich die Größe, die der Kopf braucht: `header_overhead`, 32 Bytes für den Kopf des Arrays, Typ, ID und den Kopf des Strings, dazu den Namen. Ein `msgpack::sbuffer` mit seiner Voreinstellung reserviert 8 KiB, und weil eine Nachricht ihre Puffer hält, bis sie geschrieben ist, belegte bis 0.4.0 jede wartende Nachricht mindestens 16 KiB (F35). Ein Wert, dessen Größe erst beim Packen feststeht, wie die Argumente oben, beginnt mit `value_buffer()`, 64 Bytes, und wächst bei Bedarf.

Kopf und Nutzlast kommen in eine `outgoing_message`:

#auszug("include/remote/detail/protocol.h", "struct outgoing_message {", davor: 7)

Die Verbindung schreibt `header`, `payload` und `shared_payload` nacheinander, mit einem sammelnden Schreiben (Gather-Write), das die Puffer der Reihe nach auf den Bytestrom legt, ohne sie vorher in einen Puffer zu kopieren (@kap-verbindung-senden). Das funktioniert, weil msgpack-Werte sich selbst begrenzen (@kap-grundlagen-msgpack): Der Kopf `94` kündigt vier Elemente an, die nächsten drei Werte sind Typ, ID und Name, und der vierte Wert ist das, was danach auf der Leitung folgt, egal aus welchem Puffer es kam. Der Empfänger sieht eine gewöhnliche Nachricht.

#figure(
  grid(
    columns: 2,
    column-gutter: 10pt,
    row-gutter: 5pt,
    align: (left + bottom, left + bottom),
    bytes(("94", [Array, 4]), ("00", [Anfrage]), ("07", [msgid 7]), ("a3 61 64 64", [`"add"`])),
    bytes(("92 01 02", [`[1, 2]`], farbe.api)),
    text(size: 8pt)[`header`: `pack_request_header(7, "add")`, \ gepackt von der Sitzung auf dem Strand],
    text(size: 8pt)[`payload`: `invocation::params()`, \ gepackt beim Binden],
    bytes(("94", [Array, 4]), ("01", [Antwort]), ("07", [msgid 7]), ("c0", [`nil`])),
    bytes(("03", [3], farbe.server)),
    text(size: 8pt)[`header`: `pack_result_header(7)`],
    text(size: 8pt)[`payload`: Ergebnis, gepackt von der Typlöschung],
  ),
  kind: image,
  caption: [Anfrage und Antwort aus @abb-bytes-anfrage und @abb-bytes-antwort als `outgoing_message`: je zwei Puffer, die nacheinander auf die Leitung gehen.],
) <abb-prot-kopf>

Die beiden übrigen Felder brauchen Abschnitte anderer Kapitel. `shared_payload` trägt die Parameter eines Aufrufs, der erneut gesendet werden darf: Alle Versuche teilen sich denselben Puffer, statt ihn zu kopieren, und `payload` bleibt leer (@kap-client-wiederholen). `keep_alive` hält etwas am Leben, bis die Nachricht geschrieben oder mit der Verbindung verworfen ist. Eine Antwort trägt darin den Platz ihres Aufrufs unter den Aufrufen in Bearbeitung, sodass er erst frei wird, wenn die Antwort wirklich hinaus ist (@kap-sitzung-gegendruck).

Alle Funktionen zum Packen auf einen Blick:

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Funktion][Packt][Wer sie braucht],
    [`pack_request_header`], [`[0, msgid, method, …]`], [`session::start_call` und `start_stream`, Nutzlast: die Parameter],
    [`pack_notification_header`], [`[2, method, …]`], [`notify` von Client und Peer; Grundlage der drei Folgenden],
    [`pack_result_header`], [`[1, msgid, nil, …]`], [`session::serve_request`, Nutzlast: das Ergebnis, bei einem Stream `nil`],
    [`pack_item_header`], [`[2, "remote.item", [msgid, …]]`], [`send_item`, Nutzlast: ein Element eines Streams],
    [`pack_error`], [`[1, msgid, [code, text], nil]`], [`serve_request` und `refuse`],
    [`pack_cancel`], [`[2, "remote.cancel", [msgid]]`], [`abandon_call`; `on_item` bei zu vielen Elementen],
    [`pack_credit`], [`[2, "remote.credit", [msgid, count]]`], [`start_stream` und `grant_credit`],
    [`pack_request`, `pack_notification`, `pack_result`], [ganze Nachrichten in einem Puffer], [nur noch Tests, die Nachrichten von Hand bauen],
  ),
  caption: [Die Funktionen zum Packen in `protocol.cpp`. „…“ steht für die Nutzlast, die hinter dem Kopf folgt.],
) <tab-prot-packen>

#entscheidung(
  [Argumente beim Binden serialisieren],
  lage: [Zwischen `add(1, 2)` und dem Senden liegt ein Wechsel auf den Strand der Verbindung, also womöglich ein anderer Thread und eine spätere Zeit.],
  optionen: [(a) Die Argumente als `std::tuple` aufheben und erst auf dem Strand serialisieren. Dann müssten sie kopiert oder verschoben werden und so lange leben, und alles bis zur Sitzung müsste ihre Typen kennen. (b) Sofort serialisieren und nur noch Bytes weitergeben.],
  wahl: [(b). `invocation` enthält nur Name und Bytes. Temporäre Argumente müssen den Aufruf nicht überleben, die Arbeit des Serialisierens fällt auf dem Thread des Aufrufers an statt auf dem Strand, und der Rest von `remote` muss die Argumenttypen nicht kennen. Der Preis: Eine `invocation` ist nach dem Binden nicht mehr typisiert lesbar, nur noch sendbar.],
  beleg: [#ort("include/remote/procedure.h", "    invocation<Result> operator()(const Args &... args) const {")\; Test „invocations carry the serialized arguments“.],
)

#entscheidung(
  [Nachrichten aus Kopf und Nutzlast],
  lage: [Bis 0.3.0 baute `pack_request` jede Anfrage in einem neuen Puffer: erst der Kopf, dann eine Kopie der Parameter. Antworten entstanden ebenso mit einer Kopie des Ergebnisses. Bei großen Argumenten heißt das eine zweite Kopie und eine weitere Speicheranforderung pro Nachricht.],
  optionen: [(a) Ein Puffer pro Nachricht, wie bisher. (b) Nur den Kopf neu packen und die Nutzlast in ihrem Puffer lassen; die Verbindung schreibt beide nacheinander.],
  wahl: [(b). Die Parameter gehen so auf die Leitung, wie `operator()` sie serialisiert hat, und das Ergebnis so, wie die Typlöschung es serialisiert hat. `client::async_call` und `notify` nehmen die `invocation` per Wert, damit ein temporäres Objekt seine Parameter ohne Kopie weitergibt. Zusammen mit dem sammelnden Schreiben mehrerer Nachrichten (@kap-verbindung-senden) hob das den Durchsatz gepipelineter Aufrufe im Benchmark deutlich (@kap-werkzeuge-benchmark).],
  beleg: [#ort("src/session.cpp", "request.header = pack_request_header(msgid, method);"), #ort("src/session.cpp", "response = {.header = pack_result_header(msgid), .payload = std::move(result)};")\; Commit e09122b.],
)

== Fehler auf der Leitung <kap-protokoll-fehler>

Ein Fehler der anderen Seite ist eine Antwort mit `error` ungleich `nil`. `remote` schickt `[code, message]`:

#auszug("src/protocol.cpp", "msgpack::sbuffer pack_error(")

Fünf Fehler kann die Seite melden, die einen Aufruf annimmt. Alle entstehen in der Sitzung oder in der Typlöschung, bevor oder während der Handler läuft:

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Code][Text][Entsteht, wenn …],
    [4 `unknown_procedure`], [`unknown procedure 'foo'`], [die Handler-Tabelle keinen Eintrag für den Namen hat (`serve_request`).],
    [5 `invalid_arguments`], [`expected 2 argument(s)`, \ `argument type mismatch`], [die Parameter in Zahl oder Typ nicht zur Signatur passen (`convert_arguments`).],
    [6 `procedure_failed`], [Text der Ausnahme, \ sonst `unknown exception`], [der Handler eine Ausnahme wirft, auch `operation_aborted` nach einem Abbruch (`serve_request`).],
    [10 `overloaded`], [`too many calls`], [unter den Aufrufen in Bearbeitung kein Platz frei ist (`refuse`, @kap-sitzung-gegendruck).],
    [11 `shutting_down`], [`shutting down`], [die Sitzung ausläuft, etwa bei `server::async_stop` (`refuse`, @kap-sitzung-auslaufen).],
  ),
  caption: [Die Fehler, die über die Leitung gehen, und wo sie entstehen.],
) <tab-prot-fehler>

Beim Empfang muss der Aufrufer mit jedem Fehlerobjekt zurechtkommen, auch mit denen anderer Implementierungen. `make_exception` macht daraus die Ausnahme, die der Aufrufer bekommt:

#auszug("src/protocol.cpp", "std::exception_ptr make_exception(const msgpack::object &error_obj) {")

#figure(
  table(
    columns: (1fr, 1fr),
    table.header[Fehlerobjekt][Ausnahme beim Aufrufer],
    [`[code, text]` mit `code` 4, 5, 6, 10 oder 11], [derselbe Code (`unknown_procedure`, `invalid_arguments`, `procedure_failed`, `overloaded`, `shutting_down`), mit `text` als Meldung],
    [`[code, text]` mit anderem `code`], [`procedure_failed` mit `text`],
    [ein String `text`], [`procedure_failed` mit `text`],
    [irgendetwas anderes], [`procedure_failed` mit der Textform des Objekts],
  ),
  caption: [Wie der Aufrufer Fehlerobjekte deutet.],
)

Warum nur diese fünf Codes? Nur sie beschreiben, was die andere Seite feststellen kann: Sie kennt die Prozedur nicht, die Argumente passen nicht, der Handler warf, sie hat keinen Platz, oder sie fährt herunter. Die übrigen Codes beschreiben Zustände beim Aufrufer, etwa `timed_out`, `not_connected` oder `invalid_result`. Schickte die andere Seite einen solchen Code, wäre die Meldung irreführend: Ein `timed_out` von dort sähe beim Aufrufer aus wie seine eigene Zeitgrenze und würde womöglich anders behandelt. Deshalb wird er zu `procedure_failed`.

Die Codes 10 und 11 sind mit 0.4.0 hinzugekommen und haben eine besondere Eigenschaft: Wer sie schickt, hat den Handler nicht gestartet. Deshalb gehören sie zu den Bedingungen `retryable` und `not_executed` (@kap-fehler-bedingungen), und ein Client darf einen so abgelehnten Aufruf erneut senden, auch wenn die Prozedur nicht idempotent ist (@kap-client-wiederholen). Damit diese Information beim Aufrufer ankommt, muss `make_exception` die beiden Codes durchlassen.

#entscheidung(
  [Fehlerobjekt `[code, message]`],
  lage: [msgpack-rpc legt die Form des Fehlerobjekts nicht fest. Der Aufrufer soll den Grund eines Fehlers als Code prüfen können, und der Mensch soll eine Meldung lesen können.],
  optionen: [(a) Nur ein String, wie viele Implementierungen. Dann kann der Aufrufer die Art des Fehlers nicht zuverlässig erkennen. (b) Eine Map mit Feldern. Flexibel, aber umständlich. (c) Ein Array aus Code und Meldung.],
  wahl: [(c), und großzügig beim Lesen: Was nicht diese Form hat, wird zu `procedure_failed`. Die Zahlenwerte 4, 5, 6, 10 und 11 von `remote::error` gehören damit zum Format auf der Leitung und dürfen sich nicht ändern.],
  beleg: [Kommentar an `enum class error` (#ort("include/remote/error.h", "The numeric values of `unknown_procedure`")); Tests „errors are carried as code and message“ und „errors from other msgpack-rpc implementations are reported as procedure_failed“.],
)

== Erweiterungen <kap-protokoll-erweiterungen>

msgpack-rpc kennt keinen Weg, einen Aufruf abzubrechen, und keine Antwort, die aus mehreren Teilen besteht. Für den Abbruch über die Leitung und für Streams braucht `remote` deshalb Nachrichten, die die Spezifikation nicht vorsieht. Es führt dafür keine neue Nachrichtenart ein, sondern nutzt Benachrichtigungen, deren Namen mit `remote.` beginnen. Der Kommentar am Anfang von `protocol.h` beschreibt sie:

#auszug("include/remote/detail/protocol.h", "// remote extends the protocol with notifications", bis: "// Other msgpack-rpc implementations ignore these notifications")

#figure(
  table(
    columns: (auto, auto, 1fr, 1fr),
    table.header[Name][Richtung][Wer sendet][Wer behandelt],
    [`remote.cancel` \ `[msgid]`], [Aufrufer → \ andere Seite], [`abandon_call`: wenn ein Aufruf abgebrochen wird oder seine Zeitgrenze abläuft und wenn ein Stream aufgegeben wird; `on_item` bei zu vielen Elementen], [`on_cancel`: bricht den Handler der Anfrage über ihr `cancellation_signal` ab (@kap-sitzung-abbruch)],
    [`remote.credit` \ `[msgid, count]`], [Leser → \ Schreiber], [`start_stream` mit dem ganzen Fenster, `grant_credit` mit dem Verbrauchten, sobald das ein halbes Fenster ist], [`on_credit`: erhöht den Kredit des Streams (sättigend) und weckt einen Generator, der wartet],
    [`remote.item` \ `[msgid, value]`], [Schreiber → \ Leser], [`send_item`, für jedes Element, das der Generator liefert, solange Kredit da ist], [`on_item`: legt das Element in den Puffer des Streams und weckt ein wartendes `async_next` (@kap-streams-leser)],
    [`remote.procedures` \ (Anfrage)], [beide], [jede Seite, die wissen will, was die andere anbietet], [ein gewöhnlicher Handler, den jede Seite von selbst registriert (@kap-server-introspektion)],
  ),
  caption: [Die Erweiterungen von `remote`. Die ersten drei sind Benachrichtigungen, die letzte ist eine Prozedur.],
) <tab-prot-erweiterungen>

So sehen sie auf der Leitung aus, für einen Aufruf oder Stream mit der Nachrichten-ID 7:

#figure(
  grid(
    columns: (auto, auto),
    column-gutter: 8pt,
    row-gutter: 7pt,
    align: (right + horizon, left + horizon),
    text(size: 8.5pt)[`remote.cancel`],
    bytes(("93", [Array, 3]), ("02", [Benachr.]), ("ad 72 65 6d …", [str, 13 Bytes]), ("91 07", [params `[7]`], farbe.sitzung)),
    text(size: 8.5pt)[`remote.credit`],
    bytes(("93", [Array, 3]), ("02", [Benachr.]), ("ad 72 65 6d …", [str, 13 Bytes]), ("92 07 10", [params `[7, 16]`], farbe.stream)),
    text(size: 8.5pt)[`remote.item`],
    bytes(("93", [Array, 3]), ("02", [Benachr.]), ("ab 72 65 6d …", [str, 11 Bytes]), ("92 07", [`[7, …`], farbe.stream), ("2a", [Element 42], farbe.server)),
    text(size: 8.5pt)[`remote.procedures`],
    bytes(("94", [Array, 4]), ("00", [Anfrage]), ("08", [msgid 8]), ("b1 72 65 6d …", [str, 17 Bytes]), ("90", [params `[]`], farbe.api)),
  ),
  kind: image,
  caption: [Die Erweiterungen Byte für Byte. Ein Element ist zweigeteilt wie eine Anfrage: Den Kopf bis zur msgid packt `pack_item_header`, das Element selbst (grün) folgt als Nutzlast, so wie der Generator es geliefert und die Typlöschung es serialisiert hat.],
) <abb-prot-erweiterungen>

=== Ein Stream auf der Leitung

Ein Stream ist eine Anfrage, die vor ihrer Antwort Elemente bekommt. Die lesende Seite gewährt Kredit, die schreibende Seite schickt höchstens so viele Elemente, wie sie Kredit hat, und die Antwort beendet den Stream. @abb-prot-stream zeigt den Ablauf für `count(3)` mit einem Fenster von zwei Elementen (Voreinstellung von `options::stream_window`: 16).

#figure(
  sequenz(
    (([Lesende Seite], farbe.stream), ([Schreibende Seite], farbe.sitzung)),
    (
      (0, 1, [`[0, 7, "count", [3]]` + `remote.credit [7, 2]`]),
      (1, 1, [Handler liefert den Generator; Kredit 2]),
      (1, 0, [`remote.item [7, 0]`], farbe.stream),
      (1, 0, [`remote.item [7, 1]`], farbe.stream),
      (1, 1, [Kredit 0: Element 2 ist erzeugt und wartet]),
      (0, 0, [`async_next` nimmt Element 0: halbes Fenster verbraucht]),
      (0, 1, [`remote.credit [7, 1]`]),
      (1, 0, [`remote.item [7, 2]`], farbe.stream),
      (1, 0, [`[1, 7, nil, nil]`: Ende des Streams]),
    ),
    breite: 7.6,
  ),
  kind: image,
  caption: [Ein Stream mit `stream_window = 2`. Den ersten Kredit hängt `start_stream` in denselben Puffer wie die Anfrage.],
) <abb-prot-stream>

Dass Anfrage und erster Kredit in einem Puffer stehen, ist kein Zufall: So gehen beide hinaus oder keine. Ginge nur die Anfrage hinaus und scheiterte das Senden des Kredits, könnte die lesende Seite ihre Nachrichten-ID schon wieder freigeben, während die andere Seite den Stream noch bedient. Die Einzelheiten von Fenster, Kredit und Nachschub erklärt @kap-streams-kredit.

=== Ein Abbruch auf der Leitung

#figure(
  sequenz(
    (([Aufrufer], farbe.client), ([Andere Seite], farbe.sitzung)),
    (
      (0, 1, [`[0, 8, "slow", []]`]),
      (1, 1, [Handler wartet, etwa auf einen Timer]),
      (0, 0, [Zeitgrenze abgelaufen: der Aufruf endet mit `timed_out`]),
      (0, 1, [`remote.cancel [8]`], farbe.fehler),
      (1, 1, [`on_cancel`: Handler endet mit `operation_aborted`]),
      (1, 0, [`[1, 8, [6, "…"], nil]`]),
      (0, 0, [späte Antwort verworfen, msgid 8 wieder frei]),
    ),
    breite: 7.6,
  ),
  kind: image,
  caption: [Ein Aufruf, dessen Zeitgrenze abläuft. Auch ein abgebrochener Aufruf wird beantwortet: Erst die Antwort gibt seine Nachrichten-ID frei.],
) <abb-prot-abbruch>

Wird ein Aufruf abgebrochen oder läuft seine Zeitgrenze ab, gibt die Sitzung ihn auf und schickt `remote.cancel`. Die andere Seite bricht den Handler ab, und sein Fehler geht als gewöhnliche Antwort zurück. Der Aufrufer wartet darauf nicht mehr; die Sitzung verwirft die Antwort, sobald sie kommt, und gibt erst dann die ID frei (@kap-sitzung-ausgehend, @kap-sitzung-abbruch).

=== Regeln für die Erweiterungen

- *Am Limit und beim Auslaufen behandelt.* `remote.cancel`, `remote.credit` und `remote.item` behandelt die Sitzung immer, auch wenn alle Plätze für Aufrufe belegt sind oder sie gerade ausläuft. Ein Abbruch kann einen Platz frei machen, und die Streams, zu denen Kredit und Elemente gehören, haben ihren Platz schon (@kap-sitzung-gegendruck).
- *Falsche Form wird ignoriert.* Haben die Parameter nicht die erwartete Form, liefern `parse_cancel`, `parse_credit` und `parse_item` nichts, und die Sitzung übergeht die Nachricht (Test „malformed cancellations are ignored“). Ebenso übergeht sie eine msgid, zu der nichts mehr läuft: Die Antwort kann sich mit dem Abbruch gekreuzt haben.
- *Zu viele Elemente sind ein Fehler.* Schickt die andere Seite mehr Elemente, als Kredit gewährt war, scheitert der Stream mit `protocol_error` („more items than credited“), und die lesende Seite schickt `remote.cancel` (Test „items beyond the room granted fail a stream with protocol_error“). Die Verbindung bleibt offen.
- *Kredit sättigt.* Wer mehr Kredit gewährt, als in 64 Bit passt, gewinnt nichts: `on_credit` bleibt beim größten Wert stehen, statt überzulaufen.

=== `remote.procedures`: eine Prozedur, keine Benachrichtigung

Die vierte Erweiterung braucht eine Antwort, also ist sie eine Anfrage, und damit eine ganz gewöhnliche Prozedur:

#auszug("include/remote/introspection.h", "inline constexpr procedure<\"remote.procedures\"", zeilen: 1, davor: 8)

Jeder Client und jeder Server registriert dafür einen Handler, sobald die eigenen Prozeduren feststehen: der Server in `start()`, der Client beim ersten Verbinden. Der Handler entsteht mit `make_handler` wie jeder andere und liefert die sortierten Namen; die Sitzung kennt keinen Sonderfall dafür (@kap-server-introspektion). Für den Server des Beispiels sieht die Antwort so aus: `[1, 8, nil, ["kv.erase", "kv.get", "kv.keys", "kv.put", "remote.procedures"]]`.

=== Der reservierte Präfix

Weil die Sitzung Benachrichtigungen mit diesen Namen selbst behandelt, darf kein Nutzer einen Handler unter einem solchen Namen registrieren. Eine Prozedur `remote.cancel` ließe sich zwar als Anfrage aufrufen, als Benachrichtigung aber nie, und eine Prozedur `remote.procedures` stieße mit der eingebauten zusammen. `remote` reserviert deshalb alle Namen, die mit `remote.` beginnen:

#auszug("include/remote/procedure.h", "constexpr bool reserved_name(std::string_view name) noexcept {", davor: 3)

Jede Überladung von `add_procedure`, auf dem Server wie auf dem Client, trägt die Bedingung `(!detail::reserved_name(Name.view()))` in ihrer `requires`-Klausel. Weil der Name ein Template-Argument ist, steht er zur Übersetzungszeit fest, und eine Registrierung unter `remote.ping` übersetzt nicht; `remote` und `remotely.ping` sind erlaubt (#ort("tests/test_procedure.cpp", "static_assert(!registrable<decltype(reserved), void (*)()>);")). Dass es eine Bedingung ist und kein `static_assert`, hat einen Grund: Nur eine Bedingung lässt sich in einem Test mit einem Concept als „nicht aufrufbar“ prüfen (@kap-techniken). Aufrufen darf man Prozeduren mit reservierten Namen dagegen, sonst ginge `remote::procedures` nicht.

#entscheidung(
  [Erweiterungen als Benachrichtigungen mit reserviertem Präfix],
  lage: [Abbruch über die Leitung und Streams brauchen Nachrichten, die msgpack-rpc nicht kennt. `remote` soll trotzdem mit anderen Implementierungen sprechen können.],
  optionen: [(a) Neue Nachrichtentypen 3, 4, … Andere Implementierungen und `parse_message` selbst hielten sie für einen Protokollfehler und schlössen die Verbindung. (b) Anfragen mit reservierten Namen. Jede bräuchte eine eigene Nachrichten-ID und eine Antwort; ein Kredit oder ein Element je Antwort verdoppelte den Verkehr eines Streams. (c) Benachrichtigungen mit reservierten Namen. Sie haben keine ID und keine Antwort, und andere Implementierungen behandeln sie als Aufruf einer unbekannten Prozedur ohne Antwort.],
  wahl: [(c) für alles, was keine Antwort braucht, und eine gewöhnliche Prozedur für `remote.procedures`, das eine braucht. Die Parameter sind gewöhnliche `params`-Arrays, sodass `parse_message` die Erweiterungen ohne Änderung zerlegt. Der Präfix `remote.` ist ganz reserviert, damit künftige Erweiterungen keinen Nutzercode brechen.],
  beleg: [#ort("include/remote/detail/protocol.h", "// remote extends the protocol with notifications"), #ort("src/session.cpp", "if (notif.method == cancel_method) {")\; Tests „cancellations are notifications that carry the msgid“, „servers list the procedures they serve“; Commit 19e59b9.],
)

== Zusammenarbeit mit anderen Implementierungen

Auf der Leitung ist `remote` gewöhnliches msgpack-rpc. Jede Implementierung, die das Protokoll spricht, kann mit einem `remote`-Server reden oder einen `remote`-Client bedienen. Zu beachten ist:

- *Antworten in beliebiger Reihenfolge* sind erlaubt; die Sitzung ordnet sie über die Nachrichten-ID zu.
- *Fehlerobjekte* schickt `remote` als `[code, message]`. Wer nur einen String erwartet, bekommt ein Array. Umgekehrt versteht `remote` jedes Fehlerobjekt (@tab-prot-fehler).
- *Anfragen an den Client* darf ein fremder Server schicken. Seit 0.4.0 beantwortet ein `remote`-Client sie: mit dem Ergebnis seines Handlers, wenn er die Prozedur registriert hat, sonst mit `unknown_procedure` (Test „clients answer calls to procedures they do not serve with unknown_procedure“). Bis 0.3.0 verwarf er sie stillschweigend.
- *Die Erweiterungen* ignoriert eine fremde Implementierung als Benachrichtigungen unbekannter Prozeduren. Ein Abbruch erreicht ihren Handler dann nicht, er läuft zu Ende, und `remote` verwirft die späte Antwort. Streams setzen voraus, dass die andere Seite `remote.item` und `remote.credit` versteht. `remote.procedures` beantwortet eine fremde Implementierung mit einem Fehler, wie jede Prozedur, die sie nicht kennt.
- *Grenzen und Gegendruck* gelten für jede Gegenseite: zu große Nachrichten schließen die Verbindung (@kap-verbindung-grenzen), und wer mehr Aufrufe schickt, als Plätze frei sind, bekommt `[10, "too many calls"]` zurück (@kap-sitzung-gegendruck).

#fragen(
  [Wie viele Bytes hat die Anfrage `add(1, 2)` mit msgid 7, und welche davon packt die Sitzung, welche `procedure::operator()`?],
  [Warum darf eine Nachricht aus einem Kopf und einer schon serialisierten Nutzlast in zwei Puffern bestehen, und was gewinnt `remote` dadurch?],
  [Welche Gefahr bringt es, dass `request::method` ein `std::string_view` ist, und wie geht die Sitzung damit um?],
  [Was prüft `parse_message`, und was prüft es bewusst nicht?],
  [Warum wird ein Fehlercode 8 (`timed_out`) der anderen Seite beim Aufrufer zu `procedure_failed`, ein Code 10 (`overloaded`) aber nicht?],
  [Wie verhindert `procedure`, dass `add(1.5, 2)` übersetzt, obwohl `operator()` seine Parameter als `const Args &...` nimmt?],
  [Welche vier Erweiterungen setzt `remote` auf msgpack-rpc, und warum sind drei davon Benachrichtigungen und eine eine Prozedur?],
  [Warum kann kein Nutzer einen Handler unter einem Namen registrieren, der mit `remote.` beginnt, und wie wird das erzwungen?],
)
