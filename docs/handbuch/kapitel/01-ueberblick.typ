#import "../../vorlage.typ": *

// Numbers about the repository, read when the handbook is compiled, so that they follow the code.
#let zeilenzahl(pfad) = read("/" + pfad).matches("\n").len()
#let testfaelle(pfad) = read("/" + pfad).matches(regex("TEST_CASE(_METHOD)?\\(")).len()

// A table of files: (file, content) pairs under a directory, with their numbers of lines.
#let dateitabelle(verzeichnis, dateien) = {
  let summe = dateien.map(d => zeilenzahl(verzeichnis + d.at(0))).sum()
  table(
    columns: (auto, 1fr, auto),
    table.header[Datei][Inhalt][Zeilen],
    ..dateien.map(d => (raw(d.at(0)), d.at(1), align(right, str(zeilenzahl(verzeichnis + d.at(0)))))).flatten(),
    [], [*zusammen*], align(right)[*#summe*],
  )
}

#let oeffentlich = (
  ("remote.h", [bindet alle öffentlichen Header ein]),
  ("procedure.h", [`fixed_string`, `procedure<"name", R(Args...)>`, `idempotent`, `invocation<R>`, `service`, die Concepts für Argumente und Ergebnisse]),
  ("client.h", [`client` und `client_impl`: verbinden, aufrufen, Streams öffnen, wiederholen, wiederverbinden]),
  ("server.h", [`server`: Prozeduren registrieren, Verbindungen annehmen, Ströme bedienen, stoppen]),
  ("peer.h", [`peer`: die andere Seite einer Verbindung, wie ein Handler sie sieht]),
  ("context.h", [`context`: was ein Handler über seinen Aufruf erfährt]),
  ("stream.h", [`stream<T>`: die lesende Seite eines Streams]),
  ("generator.h", [`generator<T>`: die Coroutine, die die Elemente eines Streams liefert]),
  ("introspection.h", [`remote::procedures`]),
  ("options.h", [Grenzen, Zeitgrenze, Wiederholung, Gegendruck, Fenster]),
  ("error.h", [`error`, `condition` und ihre Kategorien]),
  ("transport.h", [das Concept `async_stream` für Byteströme]),
  ("pipe.h", [`make_pipe`, `pipe_stream`: die In-Memory-Pipe]),
)

#let intern = (
  ("call.h", [`pending_call`, `call_request`, `call_state`, `call_op`, `async_call`]),
  ("strand_op.h", [Bausteine für Operationen, die auf zwei Executoren laufen]),
  ("stream_state.h", [`stream_state`, `next_state`, `next_op`]),
  ("retry.h", [`retry_policy`: wie oft und nach welcher Wartezeit erneut gesendet wird]),
  ("result.h", [Ergebnisse und Elemente in den deklarierten Typ umwandeln]),
  ("handler.h", [Typlöschung der Handler, `handler_table`, Concepts für Handler]),
  ("unique_function.h", [`unique_function`: ein Funktionsbehälter, der nur verschoben wird]),
  ("protocol.h", [Nachrichten, `outgoing_message`, packen und zerlegen]),
  ("any_stream.h", [`any_stream`: Typlöschung für Byteströme]),
  ("buffers.h", [Listen von Puffern für das sammelnde Schreiben]),
  ("session.h", [`session`, `incoming_call` (von keinem öffentlichen Header eingebunden)]),
  ("connection.h", [`connection` (von keinem öffentlichen Header eingebunden)]),
  ("tcp.h", [`disable_nagle` für die Sockets, die Client und Server anlegen (von keinem öffentlichen Header eingebunden)]),
)

#let quellen = (
  ("client.cpp", [Verbinden, Wiederverbinden, Schließen des Clients]),
  ("server.cpp", [`server_impl`: Annehmen, Sitzungen, Stoppen]),
  ("session.cpp", [die Sitzung: Lesen, Verteilen, Aufrufe in beide Richtungen, Gegendruck, Streams]),
  ("connection.cpp", [Nachrichten aus dem Bytestrom lösen, sammelndes Schreiben]),
  ("call.cpp", [`call_state`, `pending_call`, Fristen]),
  ("stream.cpp", [`stream_state`, `next_state`]),
  ("peer.cpp", [`peer`]),
  ("context.cpp", [`context`]),
  ("introspection.cpp", [den Handler von `remote::procedures` registrieren]),
  ("protocol.cpp", [Nachrichten zerlegen, Köpfe packen, Fehlerobjekte deuten]),
  ("error.cpp", [Kategorien, Meldungen und Bedingungen der Fehler]),
  ("retry.cpp", [Wartezeiten mit Zufallsanteil]),
  ("pipe.cpp", [die In-Memory-Pipe und ihr Dienst]),
)

#let zeilen-header = oeffentlich.map(d => zeilenzahl("include/remote/" + d.at(0))).sum() + intern.map(d => zeilenzahl("include/remote/detail/" + d.at(0))).sum()
#let zeilen-quellen = quellen.map(d => zeilenzahl("src/" + d.at(0))).sum()

#let testdateien = ("test_client_server", "test_error", "test_generator", "test_introspection", "test_procedure", "test_protocol", "test_retry", "test_stream", "test_transport", "test_unique_function").map(n => "tests/" + n + ".cpp")

= Überblick <kap-ueberblick>

Dieses Handbuch beschreibt `remote` als Ganzes: welche Teile es gibt, wie sie zusammenspielen, nach welchen Algorithmen sie arbeiten und warum sie so gebaut sind. Es zeigt den Stand nach der Version 0.4.0, mit den Korrekturen, die seither auf `master` liegen und noch in keiner Version erschienen sind (F34 bis F40 in @kap-entscheidungen). Es ist nach Themen gegliedert und zitiert den Code direkt aus dem Repository. Die Auszüge werden beim Übersetzen des Handbuchs aus den Quelldateien gelesen, die Zeilennummern stimmen also immer mit dem Stand überein, aus dem das PDF entstand. Dasselbe gilt für die Zahlen von Zeilen und Tests in diesem Kapitel.

Neben dem Handbuch gibt es eine geführte Tour durch den Code (`docs/tour/tour.typ`), und dieselbe Tour als CodeTour für VS Code (`.tours/remote.tour`). Sie geht die Dateien in einer festen Reihenfolge durch, Station für Station, und verweist für die Hintergründe auf die Kapitel hier. Wer den Code zum ersten Mal liest, beginnt am besten mit diesem Kapitel, macht dann die Tour und liest danach die Kapitel, die ihn interessieren.

== Worum es geht

`remote` ist eine Bibliothek für entfernte Prozeduraufrufe (Remote Procedure Calls, RPC) in C++20. Ein Programm ruft eine Funktion auf, die in einem anderen Programm läuft, und bekommt das Ergebnis zurück, als wäre es ein lokaler Aufruf. Die Nachrichten folgen dem Protokoll msgpack-rpc und laufen über TCP oder einen anderen Bytestrom. Die gesamte Ein- und Ausgabe baut auf Boost.Asio und dessen Coroutinen auf.

Was `remote` von vielen anderen RPC-Bibliotheken unterscheidet, ist die Art, wie eine Prozedur beschrieben wird. Es gibt keine Schnittstellensprache (IDL) und keinen Codegenerator. Eine Prozedur ist ein C++-Objekt, dessen Typ ihren Namen und ihre Signatur trägt:

```cpp
inline constexpr remote::procedure<"add", int(int, int)> add;
```

Diese eine Zeile steht in einem Header, den beide Seiten einbinden. Der Name ist ein Template-Argument: Er gehört zum Typ, kann nicht ins Leere zeigen, und zwei Prozeduren mit verschiedenen Namen sind verschiedene Typen. Die eine Seite registriert für die Prozedur einen Handler, die andere ruft sie mit Argumenten auf:

```cpp
server.add_procedure(add, [](int a, int b) { return a + b; });   // Server
int sum = co_await client.async_call(add(1, 2));                  // Client
```

Der Compiler prüft beide Seiten gegen dieselbe Deklaration. Ein Handler, der nicht zu `int(int, int)` passt, übersetzt nicht, `add("eins", 2)` auch nicht, und seit 0.4.0 auch `add(1.5, 2)` nicht, denn die `1.5` würde zu `1` verengt. Typen, die msgpack nicht serialisieren kann, lehnt schon die Deklaration ab, ebenso Ergebnistypen, die nur auf fremden Speicher zeigen, wie `std::string_view`. Was der Compiler nicht prüfen kann, weil es erst zur Laufzeit feststeht, prüft `remote` beim Empfang: ob die Argumente einer Anfrage zur Signatur passen und ob das Ergebnis in den erwarteten Typ passt.

Client und Server unterscheiden sich nur darin, wer die Verbindung aufbaut. Danach sind beide Enden gleich gebaut: Auf jedem sitzt eine Sitzung, die Aufrufe schickt und Aufrufe annimmt. Ein Client kann deshalb selbst Prozeduren anbieten, und ein Handler kann die andere Seite über seinen Kontext zurückrufen.

#erklaeren[`remote` ist eine typisierte msgpack-rpc-Bibliothek für C++20 auf Boost.Asio. Man deklariert eine Prozedur einmal, als `procedure<"add", int(int, int)> add`, in einem Header, den beide Seiten teilen. Dieses eine Objekt prüft zur Übersetzungszeit den Handler und jeden Aufruf. Es gibt keine IDL und keinen Codegenerator. Auf der Leitung ist es msgpack-rpc, also offen für andere Sprachen. Jede Verbindung ist an beiden Enden eine Sitzung, deshalb können beide Seiten Prozeduren anbieten und aufrufen. Die API folgt dem Modell von Asio: Completion Tokens, Abbruch pro Aufruf bis in den Handler der anderen Seite, ein Strand pro Verbindung statt Locks, Pipelining, Streams mit Gegendruck und Handler, die nebenläufig laufen und selbst asynchron sein dürfen.]

== Was remote kann

- *Typsichere Prozeduren.* Name und Signatur stehen im Typ. Argumente, Ergebnis und Handler werden zur Übersetzungszeit geprüft, auch auf verengende Umwandlungen. Erlaubt ist jeder Typ, den msgpack serialisieren kann: Zahlen, Strings, Container der Standardbibliothek, `std::optional`, `std::tuple` und eigene Strukturen mit `MSGPACK_DEFINE`. `remote::service` fasst die Prozeduren einer Schnittstelle zusammen und übersetzt nicht, wenn zwei denselben Namen tragen.
- *Eine API im Stil von Asio.* Jede asynchrone Operation nimmt ein Completion Token: Derselbe Aufruf liefert ein Awaitable für `co_await`, ein `std::future` oder ruft einen Callback auf. Ein Aufruf endet auf dem Executor, der seinem Completion Handler zugeordnet ist, und belegt Speicher mit dessen Allocator. Er lässt sich einzeln abbrechen, auch über eine Zeitgrenze mit `||`.
- *Abbruch über die Leitung.* Ein Aufruf, der abgebrochen wird oder seine Zeitgrenze überschreitet, bricht seinen Handler auf der anderen Seite ab.
- *Zeitgrenzen.* `options::call_timeout` gibt jedem Aufruf einer Seite eine Frist, `with_timeout` einem einzelnen.
- *Asynchrone Handler.* Ein Handler darf `boost::asio::awaitable<T>` zurückgeben und selbst auf Ein- und Ausgabe warten. Aufrufe auf einer Verbindung laufen nebenläufig, ihre Antworten gehen hinaus, sobald der jeweilige Handler fertig ist. Ein synchroner Handler, der blockiert, kann auf einem Thread-Pool laufen statt auf dem Strand seiner Verbindung. Ein Handler, der `remote::context &` als ersten Parameter nimmt, erfährt etwas über seinen Aufruf.
- *Streams.* Eine Prozedur kann `remote::stream<T>` liefern. Ihr Handler gibt einen Generator zurück, der die Elemente mit `co_yield` erzeugt, und der Aufrufer liest sie, während sie ankommen. Der Leser bestimmt das Tempo, ein schneller Schreiber kann ihn nicht überfluten.
- *Pipelining.* Viele Aufrufe können gleichzeitig auf einer Verbindung unterwegs sein. Die Antworten dürfen in beliebiger Reihenfolge zurückkommen, die Nachrichten-ID ordnet sie zu.
- *Benachrichtigungen.* `notify` ruft eine Prozedur auf, ohne auf eine Antwort zu warten.
- *Aufrufe in beide Richtungen.* Ein Client kann Prozeduren anbieten, und ein Handler kann über `context::peer()` die andere Seite aufrufen, etwa um Abonnenten zu benachrichtigen.
- *Introspektion.* Jeder Client und jeder Server bietet `remote::procedures` an, das die Namen seiner Prozeduren liefert.
- *Beliebige Byteströme.* TCP ist eingebaut; Unix Domain Sockets, TLS-Ströme und In-Memory-Pipes lassen sich mit `server::serve` und `client::attach` anschließen.
- *Offen.* Auf der Leitung ist es msgpack-rpc. Die Erweiterungen für Abbruch und Streams sind Benachrichtigungen, die andere Implementierungen ignorieren.
- *Robust gegen schlechte Eingaben.* Eine fehlerhafte oder zu große Nachricht schließt nur die Verbindung, von der sie kam. Grenzen für Größe, Elementzahl und Verschachtelung verhindern, dass wenige Bytes den Speicher erschöpfen. Fuzzer füttern den Code, der Nachrichten liest, mit zufälligen Bytes.
- *Gegendruck.* Eine Verbindung bearbeitet höchstens `max_in_flight` Aufrufe der anderen Seite zugleich und hört am Limit auf zu lesen.
- *Wiederholen und Wiederverbinden.* Ein Client sendet einen gescheiterten Aufruf erneut, wenn die andere Seite ihn nicht ausgeführt hat oder die Prozedur idempotent ist, und verbindet sich neu, wenn seine Verbindung abbricht.
- *Sanftes Stoppen.* `server::async_stop` lässt die laufenden Aufrufe zu Ende laufen und lehnt neue ab, bis alle Verbindungen geschlossen sind.

Was `remote` nicht kann und was sich als Nächstes bauen ließe, steht in @kap-ausblick. Drei Grenzen sind gleich hier zu nennen: Nur Ergebnisse können Streams sein, keine Argumente. TLS bringt `remote` nicht selbst mit; ein TLS-Strom lässt sich nach seinem Handshake aber anschließen. Und erneut gesendet werden nur Aufrufe eines Clients, keine Aufrufe über einen Peer und keine Streams.

== Ein Aufruf auf einen Blick <kap-ueberblick-aufruf>

@abb-ueberblick zeigt, welche Teile ein Aufruf durchläuft. Links steht der Aufrufer, rechts der Handler. Dazwischen liegen auf der Seite des Aufrufers die typisierte API, die Operation des Aufrufs, die Sitzung und die Verbindung; auf der anderen Seite die Verbindung, die Sitzung, die Handler-Tabelle und die Typlöschung.

#figure(
  diagram(
    spacing: (10mm, 6mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.9pt,
    node((0, 0), align(center)[*Aufrufer* \ #klein[`co_await client.` \ `async_call(add(1, 2))`]], name: <caller>, width: 44mm, fill: hell(farbe.nutzer)),
    node((0, 1), align(center)[*`procedure`* \ #klein[serialisiert `[1, 2]`, \ liefert `invocation<int>`]], name: <proc>, width: 44mm, fill: hell(farbe.api)),
    node((0, 2), align(center)[*`call_op`* mit *`call_state`* \ #klein[`async_compose`; Zustand mit dem \ Allocator des Handlers]], name: <op>, width: 44mm, fill: hell(farbe.client)),
    node((0, 3), align(center)[*`session`* \ #klein[Nachrichten-ID, `calls_`, \ `pending_call` mit Timer]], name: <s1>, width: 44mm, fill: hell(farbe.sitzung)),
    node((0, 4), align(center)[*`connection`* \ #klein[Kopf und Nutzlast, \ sammelndes Schreiben]], name: <c1>, width: 44mm, fill: hell(farbe.transport)),
    node((2, 4), align(center)[*`connection`* \ #klein[lesen, zerlegen, \ Grenzen prüfen]], name: <c2>, width: 44mm, fill: hell(farbe.transport)),
    node((2, 3), align(center)[*`session`* \ #klein[`dispatch`, `incoming_call`, \ Coroutine `serve_request`]], name: <s2>, width: 44mm, fill: hell(farbe.sitzung)),
    node((2, 2), align(center)[*Handler-Tabelle* \ #klein[Suche mit dem Namen \ als `string_view`]], name: <tab>, width: 44mm, fill: hell(farbe.server)),
    node((2, 1), align(center)[*Typlöschung* \ #klein[Argumente umwandeln, Handler \ aufrufen, Ergebnis packen]], name: <erase>, width: 44mm, fill: hell(farbe.api)),
    node((2, 0), align(center)[*Handler* \ #klein[`[](int a, int b)` \ `{ return a + b; }`]], name: <handler>, width: 44mm, fill: hell(farbe.nutzer)),
    edge(<caller>, <proc>, "-|>"),
    edge(<proc>, <op>, "-|>"),
    edge(<op>, <s1>, "-|>", klein[auf den Strand], label-side: left),
    edge(<s1>, <c1>, "-|>"),
    edge(<c1>, <c2>, "-|>", bend: 18deg, klein[`[0, 7, "add", [1, 2]]`], label-side: left),
    edge(<c2>, <c1>, "-|>", bend: 18deg, klein[`[1, 7, nil, 3]`], label-side: left),
    edge(<c2>, <s2>, "-|>"),
    edge(<s2>, <tab>, "-|>"),
    edge(<tab>, <erase>, "-|>"),
    edge(<erase>, <handler>, "-|>"),
    node((1, 4), text(size: 8pt, fill: farbe.transport)[*Bytestrom*], stroke: none),
  ),
  kind: image,
  caption: [Die Stationen eines Aufrufs. Farben: Nutzercode grau, typisierte API violett, Operation des Clients blau, Sitzung blaugrün, Handler-Tabelle grün, Transport orange.],
) <abb-ueberblick>

+ `add(1, 2)` serialisiert die Argumente sofort in ein msgpack-Array `[1, 2]` und liefert eine `invocation<int>`: Name, Bytes, ob die Prozedur idempotent ist, und auf Wunsch eine eigene Zeitgrenze. Der Ergebnistyp steckt im Typ.
+ `async_call` setzt mit `async_compose` die Operation `call_op` zusammen. Ihr erster Schritt läuft, sobald `co_await` sie anstößt, auf dem Thread des Aufrufers: Er legt den Zustand `call_state` mit dem Allocator an, der dem Completion Handler zugeordnet ist, und übergibt mit `dispatch` an den Strand des Clients, der sofort weitermacht, wenn der Aufrufer schon auf ihm läuft.
+ Auf dem Strand trägt `session::start_call` den Aufruf unter einer freien Nachrichten-ID in die Tabelle `calls_` ein, stellt die Frist am Timer des `pending_call` ein, packt den Kopf `[0, 7, "add", …]` und gibt ihn mit den Parametern der Verbindung. Die legt beide mit einem sammelnden Schreiben auf den Bytestrom.
+ Auf der anderen Seite liest die Sitzung die Nachricht aus ihrer Verbindung und zerlegt sie. `dispatch` prüft, ob unter den Aufrufen in Bearbeitung ein Platz frei ist, legt ein `incoming_call` an und startet für ihn die Coroutine `serve_request` auf dem Strand dieser Verbindung.
+ `serve_request` sucht den Handler in der Handler-Tabelle. Die Typlöschung wandelt die Parameter in `std::tuple<int, int>` um, ruft den Handler auf und serialisiert sein Ergebnis; die Sitzung schickt den Kopf `[1, 7, nil, …]` mit diesen Bytes zurück.
+ Beim Aufrufer findet die Sitzung den Aufruf über die ID, legt das Ergebnis im `pending_call` ab und bricht dessen Timer ab. Die Operation wacht auf dem Strand auf, kehrt auf den Executor des Completion Handlers zurück, gibt ihren Zustand frei, wandelt das Ergebnis in `int` um und ruft den Handler auf. Der Aufrufer setzt nach `co_await` fort.

Läuft die Frist ab oder bricht der Aufrufer ab, gibt die Sitzung den Aufruf auf und schickt `remote.cancel`; die andere Seite bricht daraufhin den Handler ab. In umgekehrter Richtung läuft alles genauso: Ruft ein Handler auf dem Server über `context::peer()` eine Prozedur des Clients auf, tauschen die beiden Spalten ihre Rollen.

Jeder dieser Schritte hat ein eigenes Kapitel: die Typen in @kap-architektur und @kap-techniken, die Nachrichten in @kap-protokoll, die Verbindung in @kap-verbindung, die Sitzung in @kap-sitzung, die Operation in @kap-client, Handler-Tabelle und Typlöschung in @kap-server.

== Ein vollständiges Beispiel

Das Repository enthält ein kleines Beispiel, einen Schlüssel-Wert-Speicher. Seine Schnittstelle ist ein Header mit vier Prozeduren:

#auszug("examples/kv_store/kv_api.h", "namespace kv {", bis: "}   // namespace kv", davor: 5)

Drei der vier Prozeduren sind als `remote::idempotent` markiert: Ein Client darf sie erneut senden, wenn er nicht weiß, ob sie ausgeführt wurden, etwa nach einer Zeitgrenze (@kap-client-wiederholen). `erase` ist es nicht. Zweimal ausgeführt hätte es zwar dieselbe Wirkung, meldete beim zweiten Mal aber `false`, und der Aufrufer hielte den Schlüssel für nie vorhanden.

Der Server (`kv_server.cpp`) registriert für jede Prozedur einen Handler. Die Handler geben die Awaitables von `kv_store` zurück, einer Klasse, die jeden Zugriff auf einen eigenen Strand legt (@kap-nebenlaeufigkeit-kvstore). Den `io_context` betreiben so viele Threads, wie der Rechner Kerne hat, und `SIGINT` oder `SIGTERM` stoppen den Server. Der Client (`kv_client.cpp`) ist ein Kommandozeilenprogramm. Sein Befehl `procedures` ruft `remote::procedures` auf, das jeder Server anbietet, ohne dass `kv_api.h` es deklarieren muss:

```console
$ ./kv_server 7070 &
$ ./kv_client localhost 7070 put greeting "hello world"
$ ./kv_client localhost 7070 get greeting
hello world
$ ./kv_client localhost 7070 procedures
kv.erase
kv.get
kv.keys
kv.put
remote.procedures
```

== Wo was liegt <kap-ueberblick-repo>

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Verzeichnis][Inhalt],
    [`include/remote/`], [die öffentlichen Header (@tab-ueberblick-header)],
    [`include/remote/detail/`], [die Header der Implementierung (@tab-ueberblick-detail)],
    [`src/`], [die Quelldateien der Bibliothek (@tab-ueberblick-quellen)],
    [`tests/`], [#testdateien.len() Testdateien mit Catch2, zusammen #testdateien.map(testfaelle).sum() Testfälle in #testdateien.map(zeilenzahl).sum() Zeilen; dazu `faulty_streams.h` mit Strömen, deren Operationen scheitern oder werfen],
    [`examples/kv_store/`], [der Schlüssel-Wert-Speicher: Schnittstelle, `kv_store`, Server, Client und ein Stresstest mit vielen Threads],
    [`bench/`], [`bench_calls.cpp`: Durchsatz von Aufrufen und Streams (@kap-werkzeuge-benchmark)],
    [`fuzz/`], [zwei Harnesses für libFuzzer, `seeds.py` für den Korpus, ein Wörterbuch (@kap-werkzeuge-fuzzing)],
    [`test_package/`], [Test des Conan-Pakets],
    [`cmake/`], [Vorlage der Paketkonfiguration für `find_package(remote)`],
    [`docs/`], [dieses Handbuch, die Tour und ihre gemeinsame Vorlage `vorlage.typ`],
    [`.tours/`], [die Tour als CodeTour für VS Code],
    [`.github/workflows/`], [CI: Linux mit GCC und Clang, macOS, Windows, Sanitizer, clang-tidy, Fuzzing, Conan-Paket],
    [Wurzel], [`CMakeLists.txt`, `conanfile.py`, `requirements.txt`, `.clang-tidy`, `README.md`, `CHANGELOG.md`],
  ),
  caption: [Das Repository.],
) <tab-ueberblick-repo>

#figure(
  dateitabelle("include/remote/", oeffentlich),
  caption: [Die öffentlichen Header unter `include/remote/`.],
) <tab-ueberblick-header>

#figure(
  dateitabelle("include/remote/detail/", intern),
  caption: [Die Header unter `include/remote/detail/`.],
) <tab-ueberblick-detail>

#figure(
  dateitabelle("src/", quellen),
  caption: [Die Quelldateien unter `src/`.],
) <tab-ueberblick-quellen>

Die Bibliothek selbst umfasst damit #(zeilen-header + zeilen-quellen) Zeilen, davon #zeilen-header in Headern und #zeilen-quellen in Quelldateien. Dass so viel in Headern steht, liegt an den Templates: Alles, was von den Typen des Nutzers abhängt, muss der Compiler beim Nutzer sehen (@kap-architektur).

Die Header unter `detail/` gehören nicht zur öffentlichen API. Die meisten liegen trotzdem unter `include/`, weil Templates in den öffentlichen Headern sie brauchen: `client::async_call` und `peer::async_call` setzen mit `call.h` die Operation zusammen, `add_procedure` verpackt Handler mit `handler.h`, `notify` packt mit `protocol.h` den Kopf, `attach` und `serve` hüllen den Strom mit `any_stream.h` ein, und `stream<T>` hält einen `stream_state`. Zwei Header bindet kein öffentlicher Header ein, sondern nur Quelldateien, Tests und das Harness `fuzz_receive.cpp`: `session.h` und `connection.h`. Die öffentlichen Header kennen `session` nur als Vorwärtsdeklaration, und Änderungen an Sitzung oder Verbindung erzwingen kein Neuübersetzen des Nutzercodes (@kap-architektur).

== Begriffe <kap-ueberblick-begriffe>

Die folgenden Begriffe kommen im ganzen Handbuch vor. @kap-grundlagen erklärt die aus msgpack und Asio ausführlich, die Kapitel ab @kap-protokoll die von `remote`.

#[
#show figure: set block(breakable: true)
#figure(
  table(
    columns: (auto, 1fr),
    table.header[Begriff][Bedeutung],
    [msgpack], [Binäres Serialisierungsformat, „JSON in kompakt“. Jeder Wert beginnt mit einem Byte, das Typ und oft auch Länge angibt.],
    [msgpack-rpc], [RPC-Protokoll auf msgpack. Drei Nachrichten: Anfrage, Antwort, Benachrichtigung, jede ein msgpack-Array.],
    [Zone], [Arena-Speicher von msgpack. Ein zerlegtes msgpack-Objekt liegt in einer Zone und ist nur gültig, solange sie lebt.],
    [`object_handle`], [Ein msgpack-Objekt zusammen mit der Zone, die es besitzt.],
    [`io_context`], [Die Ereignisschleife von Asio. Threads, die `run()` aufrufen, führen ihre Handler aus.],
    [Executor], [Beschreibt, wo und wie ein Stück Arbeit läuft, etwa „auf diesem `io_context`“.],
    [Strand], [Ein Executor, der seine Arbeit nie gleichzeitig ausführt, auch wenn mehrere Threads den `io_context` betreiben. Ersetzt Locks.],
    [Coroutine], [Eine Funktion, die sich mit `co_await` unterbrechen und später fortsetzen lässt. Bei Asio hat sie den Rückgabetyp `awaitable<T>`.],
    [`co_spawn`], [Startet eine Coroutine auf einem Executor und meldet ihr Ende über ein Completion Token.],
    [Completion Token], [Ein Argument, das bestimmt, wie eine asynchrone Operation ihr Ende meldet: Callback, Future, Awaitable.],
    [Completion Handler], [Die Funktion, die eine asynchrone Operation aufruft, wenn sie fertig ist.],
    [zugeordnete Eigenschaften], [Was ein Completion Handler mitbringt: den zugeordneten Executor, auf dem er laufen will, den zugeordneten Allocator, mit dem die Operation Speicher belegt, und den Cancellation Slot, über den man sie abbricht.],
    [`async_compose`], [Baut aus einem Zustandsautomaten eine Asio-Operation, die die zugeordneten Eigenschaften ihres Handlers achtet.],
    [Abbruch: terminal, partiell, total], [Drei Stärken eines Abbruchs: danach nur noch Schließen oder Zerstören; Nebenwirkungen möglich, aber das Objekt in bekanntem Zustand; keine sichtbare Nebenwirkung.],
  ),
  caption: [Begriffe aus msgpack und Asio.],
) <tab-ueberblick-grundbegriffe>

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Begriff][Bedeutung],
    [Prozedur, `invocation`], [Eine Prozedur trägt Namen und Signatur im Typ. Eine `invocation` ist ein Aufruf mit gebundenen, schon serialisierten Argumenten.],
    [Handler], [Die Funktion, die eine Seite für eine Prozedur registriert. Bei Asio heißt auch der Completion Handler so; der Zusammenhang entscheidet.],
    [Sitzung (`session`)], [Eine Verbindung, von einem ihrer Enden aus gesehen: Sie schickt Aufrufe und nimmt Aufrufe an. Client und Server nutzen dieselbe Klasse.],
    [ausgehender, eingehender Aufruf], [Ein Aufruf, den diese Seite macht, und einer, den die andere Seite macht.],
    [Peer, Gegenseite], [Die andere Seite einer Verbindung, wie ein Handler sie über `context::peer()` erreicht.],
    [Kontext (`context`)], [Was ein Handler über seinen Aufruf erfährt: Name, ob er abgebrochen ist, Peer, Executor.],
    [Nachrichten-ID (msgid)], [Eine Zahl, die eine Antwort ihrer Anfrage zuordnet.],
    [Frist, Zeitgrenze], [Der Zeitpunkt, an dem ein Aufruf aufgibt (deadline), und die Dauer, aus der er sich ergibt (timeout).],
    [Aufrufe in Bearbeitung, Platz], [Die eingehenden Aufrufe, die eine Seite gerade bedient, höchstens `max_in_flight`. Jeder belegt einen Platz, bis seine Antwort geschrieben ist.],
    [Gegendruck], [Am Limit liest eine Seite nicht weiter, sodass die andere Seite warten muss, statt Speicher zu füllen.],
    [Auslaufen (drain)], [Eine Sitzung nimmt keine neuen Aufrufe mehr an, beendet die laufenden und schließt dann.],
    [Stream, Element, Kredit, Fenster], [Ein Ergebnis aus vielen Elementen. Der Kredit sagt, wie viele Elemente der Leser noch aufnehmen kann; das Fenster ist der Kredit zu Beginn (`stream_window`).],
    [Generator], [Eine Coroutine, die Elemente mit `co_yield` liefert: der Handler eines Streams.],
    [Versuch, Wiederholung, idempotent], [Ein Versuch ist ein Senden eines Aufrufs, eine Wiederholung sendet ihn erneut. Idempotent ist eine Prozedur, die zweimal ausgeführt so wirkt wie einmal.],
    [Wiederverbinden], [Ein Client baut eine abgebrochene Verbindung von selbst neu auf.],
    [Typlöschung, Handler-Tabelle], [Handler beliebigen Typs hinter einer einheitlichen Signatur, in einer Tabelle von Name zu Handler.],
    [Introspektion], [Eine Seite fragt mit `remote::procedures`, welche Prozeduren die andere anbietet.],
    [Bytestrom, Transport], [Worüber eine Verbindung liest und schreibt: TCP, Unix Domain Socket, TLS-Strom oder In-Memory-Pipe.],
    [sammelndes Schreiben (Gather-Write)], [Mehrere Puffer in einem Schreibvorgang, ohne sie vorher zusammenzukopieren.],
  ),
  caption: [Begriffe von `remote`.],
) <tab-ueberblick-begriffe>
]

== Wie dieses Handbuch aufgebaut ist

#table(
  columns: (auto, auto, 1fr),
  table.header[Nr][Kapitel][Worum es geht],
  [#ref(<kap-ueberblick>, supplement: none)], [Überblick], [dieses Kapitel],
  [#ref(<kap-grundlagen>, supplement: none)], [Grundlagen], [msgpack, msgpack-rpc, Asio, Coroutinen, Completion Tokens, `async_compose`, Abbruch],
  [#ref(<kap-architektur>, supplement: none)], [Architektur], [Schichten, Objekte und Besitz, Executoren, Header],
  [#ref(<kap-protokoll>, supplement: none)], [Das Protokoll], [Nachrichten Byte für Byte, Fehlerobjekte, Erweiterungen],
  [#ref(<kap-verbindung>, supplement: none)], [Die Verbindung], [Nachrichten aus dem Bytestrom, Grenzen, sammelndes Schreiben, Byteströme, Pipe],
  [#ref(<kap-sitzung>, supplement: none)], [Die Sitzung], [ausgehende und eingehende Aufrufe, Gegendruck, Abbruch, Auslaufen],
  [#ref(<kap-client>, supplement: none)], [Der Client und seine Aufrufe], [die Operation eines Aufrufs, Fristen, Wiederholen, Wiederverbinden],
  [#ref(<kap-server>, supplement: none)], [Der Server], [Typlöschung, Introspektion, Annehmen, Handler auf Executoren, Stoppen],
  [#ref(<kap-peer>, supplement: none)], [Kontext und Peer], [Aufrufe in beide Richtungen],
  [#ref(<kap-streams>, supplement: none)], [Streams], [Generator, Kredit, schreibende und lesende Seite],
  [#ref(<kap-nebenlaeufigkeit>, supplement: none)], [Nebenläufigkeit], [wer wann auf welchem Executor läuft und was er berührt],
  [#ref(<kap-lebensdauer>, supplement: none)], [Lebensdauer und Speicher], [wer was am Leben hält, Speicher von msgpack, Allocatoren],
  [#ref(<kap-fehler>, supplement: none)], [Fehler], [Fehlercodes, Bedingungen, wo welcher Fehler entsteht],
  [#ref(<kap-techniken>, supplement: none)], [C++-Techniken], [die Sprachmittel, auf denen der Entwurf beruht],
  [#ref(<kap-werkzeuge>, supplement: none)], [Build, Tests und Werkzeuge], [CMake, Tests, Sanitizer, Fuzzing, Benchmark, CI],
  [#ref(<kap-entscheidungen>, supplement: none)], [Entscheidungen und Funde], [alle Entscheidungen und Funde zum Nachschlagen],
  [#ref(<kap-ausblick>, supplement: none)], [Grenzen und Ausblick], [was `remote` nicht kann und was sich bauen ließe],
  [#ref(<kap-antworten>, supplement: none)], [Antworten], [die Antworten auf die Verständnisfragen],
)

Die Kapitel #ref(<kap-grundlagen>, supplement: none) bis #ref(<kap-protokoll>, supplement: none) legen die Grundlage. Die Kapitel #ref(<kap-verbindung>, supplement: none) bis #ref(<kap-streams>, supplement: none) gehen einen Aufruf von unten nach oben durch: Verbindung, Sitzung, Client, Server, dann die beiden Erweiterungen des einfachen Aufrufs, Rückrufe und Streams. Die Kapitel #ref(<kap-nebenlaeufigkeit>, supplement: none) bis #ref(<kap-techniken>, supplement: none) nehmen Querschnittsthemen auf, die alle Teile betreffen. Die Kapitel #ref(<kap-werkzeuge>, supplement: none) bis #ref(<kap-ausblick>, supplement: none) dienen dem Nachschlagen.

Drei Lesepfade bieten sich an. Wer schnell einen Überblick will, liest dieses Kapitel, @kap-architektur und macht die Tour. Wer einen Aufruf vollständig verstehen will, liest @kap-protokoll bis @kap-client der Reihe nach. Wer einen Server bauen will, liest @kap-server, @kap-peer und @kap-streams und schlägt die Querschnittskapitel bei Bedarf nach.

Jedes Kapitel endet mit Verständnisfragen. Die Antworten stehen in @kap-antworten. Wer `remote` erklären können will, beantwortet die Fragen am besten zuerst laut und ohne nachzusehen.

Kästen heben drei Arten von Aussagen hervor: *Merke* für den Kern eines Abschnitts, *Vorsicht* für Stellen, an denen man leicht falsch liegt, und *Zum Erklären* für eine Formulierung, die sich so im Gespräch verwenden lässt. Kästen mit dem Titel *Entscheidung* beschreiben eine Entwurfsentscheidung: die Lage, die Möglichkeiten, die Wahl und wo sie im Code oder in den Tests zu sehen ist.

#fragen(
  [Was prüft der Compiler bei `remote`, und was wird erst zur Laufzeit geprüft?],
  [Welche Stationen durchläuft ein Aufruf von `add(1, 2)` bis zur Antwort, und auf welchen Executoren laufen sie?],
  [Warum braucht `remote` keine IDL und keinen Codegenerator?],
  [Wozu dient die Nachrichten-ID, und warum vergibt die Sitzung eine ID nicht neu, solange eine Antwort darauf aussteht?],
  [Warum stehen die Header unter `detail/` im öffentlichen Include-Verzeichnis, und welche davon bindet kein öffentlicher Header ein?],
  [Wie kann eine Seite zugleich Client und Server sein?],
)
