#import "../../vorlage.typ": *

= Das Protokoll <kap-protokoll>

Die Protokollschicht übersetzt zwischen msgpack-Objekten und den drei Nachrichten von msgpack-rpc. Sie liegt in `detail/protocol.h` und `protocol.cpp`, rund 220 Zeilen, und hat keinen Zustand: nur freie Funktionen, die Nachrichten packen, zerlegen und Fehlerobjekte deuten. Dieses Kapitel zeigt zuerst, wie eine Nachricht auf der Leitung aussieht, und dann den Code, der sie erzeugt und liest.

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
  caption: [Die Anfrage `[0, 7, "add", [1, 2]]`. Violett ist der Teil, den `procedure::operator()` schon beim Binden serialisiert hat.],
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
  caption: [Die Antwort `[1, 7, nil, 3]`. Grün ist der Teil, den der Server aus dem Rückgabewert des Handlers serialisiert hat.],
) <abb-bytes-antwort>

Ruft der Client eine Prozedur auf, die der Server nicht kennt, kommt eine Fehlerantwort. Das Fehlerobjekt ist ein Array aus Code und Meldung:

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
  caption: [Die Fehlerantwort `[1, 7, [4, "unknown procedure 'foo'"], nil]`. Code 4 ist `remote::error::unknown_procedure`.],
) <abb-bytes-fehler>

Eine Benachrichtigung hat keine ID: `notify(log_event("started"))` wird zu `[2, "log_event", ["started"]]`.

== Nachrichten zerlegen <kap-protokoll-zerlegen>

Was die Verbindung liefert, ist ein beliebiges msgpack-Objekt. `parse_message` prüft, ob es eine gültige Nachricht ist, und macht daraus einen von drei Typen:

#auszug("include/remote/detail/protocol.h", "// The msgpack::object and std::string_view members refer", bis: "message parse_message(const msgpack::object &obj);")

Die drei Strukturen sind bewusst schlicht. Sie kopieren nichts: `params`, `error` und `result` sind `msgpack::object`, also Sichten in die Zone der Nachricht, und `method` ist ein `std::string_view` auf die Bytes des Namens. Damit sind sie trivial kopierbar und billig, aber nur gültig, solange das `object_handle` der Nachricht lebt. Wer eine `request` aufhebt, muss das Handle mit aufheben. Der Server tut genau das (@kap-server-anfrage).

`std::variant` ist hier ein Summentyp: Eine Nachricht ist genau eines von dreien. Die Aufrufer fragen mit `std::get_if`, welche es ist, und verwerfen, was sie nicht erwarten. Der Client verwirft Anfragen und Benachrichtigungen vom Server, der Server verwirft Antworten.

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
  caption: [Was `parse_message` prüft. Jede Verletzung wirft `system_error` mit `error::protocol_error`.],
)

Was `parse_message` nicht prüft, ist der Inhalt von `params`, `error` und `result`. Ob die Parameter zur Prozedur passen, weiß nur der Server, der den Handler kennt (@kap-server-typloeschung). Ob das Ergebnis zum erwarteten Typ passt, weiß nur der Client (@kap-client-ergebnis).

=== Der Methodenname ohne Kopie

#auszug("src/protocol.cpp", "// The name is not copied", bis: "    return {obj.via.str.ptr, obj.via.str.size};")

#entscheidung(
  [Methodenname als `std::string_view`],
  lage: [Jede Anfrage trägt einen Methodennamen. Der Server braucht ihn nur, um den Handler in einer Tabelle zu suchen.],
  optionen: [(a) Den Namen in einen `std::string` kopieren, eine Speicheranforderung pro Anfrage, sobald der Name länger als die Small-String-Optimierung ist. (b) Ein `std::string_view` auf die Bytes in der Zone und eine Tabelle, die mit `std::string_view` suchen kann.],
  wahl: [(b). Die Tabelle `handlers_` hat einen transparenten Hash und `std::equal_to<>`, sodass `find` direkt mit dem `string_view` sucht (heterogene Suche, C++20). Der Name lebt so lange wie das Handle der Nachricht, und das Handle lebt so lange wie die Bearbeitung der Anfrage.],
  beleg: [#ort("src/server.cpp", "struct transparent_string_hash"); bis Version 0.2.0 war `method` ein `std::string`.],
)

== Nachrichten packen <kap-protokoll-packen>

Gepackt wird in zwei Schritten. Den ersten macht die typisierte API: `procedure::operator()` serialisiert die Argumente zu einem msgpack-Array.

#auszug("include/remote/procedure.h", "    invocation<Result> operator()(const Args &... args) const {", markiert: ("pack_array", "(packer.pack(args), ...)"))

`pack_array(sizeof...(Args))` schreibt den Kopf des Arrays, die Faltung `(packer.pack(args), ...)` dann jedes Argument in der Reihenfolge der Parameter. Die Faltung über den Komma-Operator garantiert diese Reihenfolge; bei Funktionsargumenten wäre sie nicht festgelegt.

Den zweiten Schritt macht die Protokollschicht. Sie baut den Rahmen der Nachricht und hängt die schon serialisierten Argumente unverändert an:

#auszug("src/protocol.cpp", "msgpack::sbuffer pack_request(", markiert: ("buffer.write(params.data(), params.size());",))

Das funktioniert, weil msgpack-Werte sich selbst begrenzen (@kap-grundlagen-msgpack): Der Kopf `94` kündigt vier Elemente an, die nächsten drei Werte sind Typ, ID und Name, und der vierte Wert ist das, was danach im Puffer steht, egal wie es entstanden ist. `pack_result` arbeitet genauso mit dem serialisierten Rückgabewert des Handlers.

#entscheidung(
  [Argumente beim Binden serialisieren],
  lage: [Zwischen `add(1, 2)` und dem Senden liegt ein Wechsel auf den Strand des Clients, also womöglich ein anderer Thread und eine spätere Zeit.],
  optionen: [(a) Die Argumente als `std::tuple` aufheben und erst auf dem Strand serialisieren. Dann müssten sie kopiert oder verschoben werden und so lange leben. (b) Sofort serialisieren und nur noch Bytes weitergeben.],
  wahl: [(b). `invocation` enthält nur Name und Bytes. Temporäre Argumente müssen den Aufruf nicht überleben, die Arbeit des Serialisierens fällt auf dem Thread des Aufrufers an statt auf dem Strand, und der Rest von `remote` muss die Argumenttypen nicht kennen.],
  beleg: [#ort("include/remote/procedure.h", "    invocation<Result> operator()(const Args &... args) const {")],
)

Ein Nebeneffekt der sofortigen Serialisierung: `add(1.5, 2)` übersetzt, weil `1.5` in `int` umgewandelt wird, bevor `operator()` es sieht. Die Parameter von `operator()` sind `const Args &...`, also gelten die üblichen Umwandlungen von C++. @kap-ausblick nennt Concepts als Weg, solche verengenden Umwandlungen abzulehnen.

== Fehler auf der Leitung <kap-protokoll-fehler>

Ein Fehler vom Server ist eine Antwort mit `error` ungleich `nil`. `remote` schickt `[code, message]`:

#auszug("src/protocol.cpp", "msgpack::sbuffer pack_error(")

Beim Empfang muss der Client mit jedem Fehlerobjekt zurechtkommen, auch mit denen anderer Implementierungen. `make_exception` macht daraus die Ausnahme, die der Aufrufer bekommt:

#auszug("src/protocol.cpp", "std::exception_ptr make_exception(const msgpack::object &error_obj) {")

#figure(
  table(
    columns: (1fr, 1fr),
    table.header[Fehlerobjekt][Ausnahme beim Aufrufer],
    [`[4, text]`, `[5, text]` oder `[6, text]`], [`unknown_procedure`, `invalid_arguments` oder `procedure_failed`, mit `text` als Meldung],
    [`[code, text]` mit anderem `code`], [`procedure_failed` mit `text`],
    [ein String `text`], [`procedure_failed` mit `text`],
    [irgendetwas anderes], [`procedure_failed` mit der Textform des Objekts],
  ),
  caption: [Wie der Client Fehlerobjekte deutet.],
)

Warum nur die Codes 4, 5 und 6? Nur sie kann ein Server sinnvoll melden: Er kennt die Prozedur nicht, die Argumente passen nicht, oder der Handler warf. Die übrigen Codes beschreiben Zustände auf der Seite des Clients, etwa `timed_out` oder `not_connected`. Schickte ein Server einen solchen Code, wäre die Meldung irreführend, deshalb wird sie zu `procedure_failed`.

#entscheidung(
  [Fehlerobjekt `[code, message]`],
  lage: [msgpack-rpc legt die Form des Fehlerobjekts nicht fest. Der Client soll den Grund eines Fehlers als Code prüfen können, und der Mensch soll eine Meldung lesen können.],
  optionen: [(a) Nur ein String, wie viele Implementierungen. Dann kann der Client die Art des Fehlers nicht zuverlässig erkennen. (b) Eine Map mit Feldern. Flexibel, aber umständlich. (c) Ein Array aus Code und Meldung.],
  wahl: [(c), und großzügig beim Lesen: Was nicht diese Form hat, wird zu `procedure_failed`. Die Zahlenwerte 4, 5 und 6 von `remote::error` gehören damit zum Format auf der Leitung und dürfen sich nicht ändern.],
  beleg: [Kommentar an `enum class error` in `error.h`; Test „errors from other msgpack-rpc implementations are reported as procedure_failed“.],
)

== Zusammenarbeit mit anderen Implementierungen

Weil `remote` nichts über msgpack-rpc hinaus erfindet, kann jede Implementierung, die das Protokoll spricht, mit einem `remote`-Server reden oder einen `remote`-Client bedienen. Zu beachten ist nur:

- Ein fremder Server darf Antworten in beliebiger Reihenfolge schicken; der Client kommt damit zurecht.
- Ein fremder Client erhält Fehler als `[code, message]`. Wer nur einen String erwartet, bekommt ein Array.
- Ein fremder Server darf Anfragen und Benachrichtigungen an den Client schicken; der `remote`-Client verwirft sie stillschweigend.
- Die Grenzen aus `options` gelten auch für fremde Gegenstellen (@kap-verbindung-grenzen).

#fragen(
  [Wie viele Bytes hat die Anfrage `add(1, 2)` mit msgid 7, und woraus bestehen sie?],
  [Warum darf `pack_request` die serialisierten Argumente einfach anhängen?],
  [Welche Gefahr bringt es, dass `request::method` ein `std::string_view` ist, und wie geht der Server damit um?],
  [Was prüft `parse_message`, und was prüft es bewusst nicht?],
  [Warum wird ein Fehlercode 8 (`timed_out`) vom Server beim Client zu `procedure_failed`?],
  [Warum ist die Reihenfolge der Argumente in `(packer.pack(args), ...)` festgelegt?],
)
