#import "../../vorlage.typ": *

= Überblick <kap-ueberblick>

Dieses Handbuch beschreibt `remote` als Ganzes: welche Teile es gibt, wie sie zusammenspielen, nach welchen Algorithmen sie arbeiten und warum sie so gebaut sind. Es ist nach Themen gegliedert und zitiert den Code direkt aus dem Repository. Die Auszüge werden beim Übersetzen des Handbuchs aus den Quelldateien gelesen, die Zeilennummern stimmen also immer mit dem Stand überein, aus dem das PDF entstand.

Neben dem Handbuch gibt es eine geführte Tour durch den Code (`docs/tour/tour.typ`). Sie geht die Dateien in einer festen Reihenfolge durch, Station für Station, und verweist für die Hintergründe auf die Kapitel hier. Wer den Code zum ersten Mal liest, beginnt am besten mit diesem Kapitel, macht dann die Tour und liest danach die Kapitel, die ihn interessieren.

== Worum es geht

`remote` ist eine Bibliothek für entfernte Prozeduraufrufe (Remote Procedure Calls, RPC) in C++20. Ein Programm ruft eine Funktion auf, die in einem anderen Programm läuft, und bekommt das Ergebnis zurück, als wäre es ein lokaler Aufruf. Die Nachrichten folgen dem Protokoll msgpack-rpc und laufen über TCP. Die gesamte Ein- und Ausgabe baut auf Boost.Asio und dessen Coroutinen auf.

Was `remote` von vielen anderen RPC-Bibliotheken unterscheidet, ist die Art, wie eine Prozedur beschrieben wird. Es gibt keine Schnittstellensprache (IDL) und keinen Codegenerator. Eine Prozedur ist ein C++-Objekt, das ihren Namen trägt und ihre Signatur im Typ:

```cpp
inline constexpr remote::procedure<int(int, int)> add{"add"};
```

Diese eine Zeile steht in einem Header, den Client und Server beide einbinden. Der Server registriert dafür eine Funktion, der Client ruft die Prozedur mit Argumenten auf:

```cpp
server.add_procedure(add, [](int a, int b) { return a + b; });   // Server
int sum = co_await client.async_call(add(1, 2));                  // Client
```

Der Compiler prüft beide Seiten gegen dieselbe Signatur. Ein Handler, der nicht zu `int(int, int)` passt, übersetzt nicht, und `add("eins", 2)` auch nicht. Was der Compiler nicht prüfen kann, weil es erst zur Laufzeit feststeht, prüft `remote` beim Empfang: ob die Argumente einer Anfrage zur Signatur passen und ob das Ergebnis in den erwarteten Typ passt.

#erklaeren[`remote` ist eine typisierte msgpack-rpc-Bibliothek für C++20 auf Boost.Asio-Coroutinen. Man deklariert eine Prozedur einmal, als `procedure<int(int, int)> add{"add"}`, in einem Header, den Client und Server teilen. Dieses eine Objekt prüft zur Übersetzungszeit den Handler auf dem Server und den Aufruf auf dem Client. Es gibt keine IDL und keinen Codegenerator. Auf der Leitung ist es reines msgpack-rpc über TCP, also offen für andere Sprachen. Die API folgt dem Modell von Asio: Completion Tokens für `co_await`, Futures oder Callbacks, Abbruch und Zeitgrenzen pro Aufruf, ein Strand pro Verbindung statt Locks, Pipelining und Handler, die nebenläufig laufen und selbst asynchron sein dürfen.]

== Was remote kann

- *Typsichere Prozeduren.* Argumente und Ergebnis werden zur Übersetzungszeit geprüft. Erlaubt ist jeder Typ, den msgpack serialisieren kann: Zahlen, Strings, Container der Standardbibliothek, `std::optional`, `std::tuple` und eigene Strukturen mit `MSGPACK_DEFINE`.
- *Eine API im Stil von Asio.* Jede asynchrone Operation nimmt ein Completion Token. Derselbe Aufruf liefert je nach Token ein Awaitable für `co_await`, ein `std::future` oder ruft einen Callback auf. Jeder Aufruf lässt sich einzeln abbrechen, auch über eine Zeitgrenze mit `||`.
- *Zeitgrenzen.* `options::call_timeout` gibt jedem Aufruf eines Clients eine Frist, `with_timeout` einem einzelnen.
- *Asynchrone Handler.* Ein Handler auf dem Server darf `boost::asio::awaitable<T>` zurückgeben und selbst auf Ein- und Ausgabe warten. Anfragen auf einer Verbindung laufen nebenläufig, ihre Antworten gehen hinaus, sobald der jeweilige Handler fertig ist.
- *Pipelining.* Viele Aufrufe können gleichzeitig auf einer Verbindung unterwegs sein. Die Antworten dürfen in beliebiger Reihenfolge zurückkommen, die Nachrichten-ID ordnet sie zu.
- *Benachrichtigungen.* `notify` ruft eine Prozedur auf, ohne auf eine Antwort zu warten.
- *Offen.* Auf der Leitung ist es msgpack-rpc ohne Erweiterungen. Implementierungen in anderen Sprachen können mit `remote` sprechen.
- *Robust gegen schlechte Eingaben.* Eine fehlerhafte oder zu große Nachricht schließt nur die Verbindung, von der sie kam. Grenzen für Größe, Elementzahl und Verschachtelung verhindern, dass wenige Bytes den Speicher erschöpfen.

Was `remote` nicht kann, steht in @kap-ausblick: Es gibt keinen Gegendruck (Backpressure), kein TLS, und der Client beantwortet keine Anfragen des Servers.

== Ein Aufruf auf einen Blick <kap-ueberblick-aufruf>

@abb-ueberblick zeigt, welche Teile ein Aufruf durchläuft. Links steht der Aufrufer, rechts der Handler. Dazwischen liegen auf jeder Seite drei Schichten: die typisierte API, der Endpunkt (`client` oder `server`) und die Verbindung, die Bytes über TCP schiebt.

#figure(
  diagram(
    spacing: (9mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.9pt,
    node((0, 0), align(center)[*Aufrufer* \ #klein[`co_await client.` \ `async_call(add(1, 2))`]], name: <caller>, width: 38mm, fill: hell(farbe.nutzer)),
    node((0, 1), align(center)[*`procedure`* \ #klein[serialisiert `[1, 2]` \ → `invocation<int>`]], name: <proc>, width: 38mm, fill: hell(farbe.api)),
    node((0, 2), align(center)[*`client`* \ #klein[msgid, wartender Aufruf, \ Zeitgrenze]], name: <client>, width: 38mm, fill: hell(farbe.client)),
    node((0, 3), align(center)[*`connection`* \ #klein[Schreib-Queue, \ Zerlegen in Nachrichten]], name: <c1>, width: 38mm, fill: hell(farbe.transport)),
    node((2, 3), align(center)[*`connection`* \ #klein[eine pro Verbindung, \ eigener Strand]], name: <c2>, width: 38mm, fill: hell(farbe.transport)),
    node((2, 2), align(center)[*`server`* \ #klein[Leseschleife, \ eine Coroutine je Anfrage]], name: <server>, width: 38mm, fill: hell(farbe.server)),
    node((2, 1), align(center)[*Typlöschung* \ #klein[Argumente prüfen, Handler \ aufrufen, Ergebnis packen]], name: <erase>, width: 38mm, fill: hell(farbe.api)),
    node((2, 0), align(center)[*Handler* \ #klein[`[](int a, int b)` \ `{ return a + b; }`]], name: <handler>, width: 38mm, fill: hell(farbe.nutzer)),
    edge(<caller>, <proc>, "-|>"),
    edge(<proc>, <client>, "-|>"),
    edge(<client>, <c1>, "-|>"),
    edge(<c1>, <c2>, "-|>", bend: 18deg, klein[`[0, 7, "add", [1, 2]]`], label-side: left),
    edge(<c2>, <c1>, "-|>", bend: 18deg, klein[`[1, 7, nil, 3]`], label-side: left),
    edge(<c2>, <server>, "-|>"),
    edge(<server>, <erase>, "-|>"),
    edge(<erase>, <handler>, "-|>"),
    node((1, 3), text(size: 8pt, fill: farbe.transport)[*TCP*], stroke: none),
  ),
  caption: [Die Stationen eines Aufrufs. Farben: Nutzercode grau, typisierte API violett, Client blau, Server grün, Transport orange.],
) <abb-ueberblick>

+ `add(1, 2)` serialisiert die Argumente sofort in ein msgpack-Array `[1, 2]` und liefert eine `invocation<int>`: Name, Bytes und den Ergebnistyp im Typ.
+ `async_call` vergibt eine Nachrichten-ID, baut daraus die Anfrage `[0, msgid, "add", [1, 2]]` und startet eine Coroutine auf dem Strand des Clients.
+ Die Coroutine trägt den Aufruf in eine Tabelle wartender Aufrufe ein, übergibt die Anfrage der Verbindung und wartet auf einen Timer, der zur Frist abläuft.
+ Auf dem Server liest die Leseschleife der Verbindung die Anfrage, zerlegt sie und startet für sie eine eigene Coroutine.
+ Diese Coroutine sucht den Handler, wandelt die Argumente in `std::tuple<int, int>` um, ruft den Handler auf und packt das Ergebnis in die Antwort `[1, msgid, nil, 3]`.
+ Auf dem Client findet die Leseschleife den wartenden Aufruf über die ID, legt das Ergebnis ab und bricht dessen Timer ab. Der Aufrufer wacht auf, und `remote` wandelt das Ergebnis in `int` um.

Jeder dieser Schritte hat ein eigenes Kapitel: die Typen in @kap-architektur und @kap-techniken, die Nachrichten in @kap-protokoll, die Verbindung in @kap-verbindung, Client und Server in @kap-client und @kap-server.

== Ein vollständiges Beispiel

Das Repository enthält ein kleines Beispiel, einen Schlüssel-Wert-Speicher. Seine Schnittstelle ist ein Header mit vier Prozeduren:

#auszug("examples/kv_store/kv_api.h", "namespace kv {", bis: "}   // namespace kv")

Der Server (`kv_server.cpp`) registriert für jede Prozedur einen Handler und lässt den `io_context` auf so vielen Threads laufen, wie der Rechner Kerne hat. Die Daten liegen in `kv_store`, einer Klasse, die jeden Zugriff auf einen eigenen Strand legt (@kap-nebenlaeufigkeit-kvstore). Der Client (`kv_client.cpp`) ist ein Kommandozeilenprogramm:

```console
$ ./kv_server 7070 &
$ ./kv_client localhost 7070 put greeting "hello world"
$ ./kv_client localhost 7070 get greeting
hello world
```

== Wo was liegt <kap-ueberblick-repo>

#block(breakable: false)[
```
remote/
├── include/remote/            öffentliche Header
│   ├── remote.h               bindet alles ein
│   ├── procedure.h            procedure<R(Args...)>, invocation<R>         (89 Zeilen)
│   ├── client.h               client, client_impl, async_call             (212)
│   ├── server.h               server, add_procedure, Typlöschung          (158)
│   ├── options.h              Grenzen und Zeitgrenze                       (32)
│   ├── error.h                enum class error, error_category             (37)
│   └── detail/
│       ├── connection.h       TCP-Strom von msgpack-Nachrichten            (51)
│       └── protocol.h         msgpack-rpc packen und zerlegen              (73)
├── src/                       client.cpp, server.cpp, connection.cpp,
│                              protocol.cpp, error.cpp                     (783)
├── tests/                     test_protocol.cpp, test_client_server.cpp   (880)
├── examples/kv_store/         Schlüssel-Wert-Speicher mit Stresstest      (371)
├── test_package/              Test des Conan-Pakets
├── docs/                      dieses Handbuch und die Tour
├── CMakeLists.txt, conanfile.py, requirements.txt, .clang-tidy
└── .github/workflows/ci.yml   CI: Linux, macOS, Windows, Sanitizer, clang-tidy
```
]

Die Bibliothek selbst umfasst rund 1450 Zeilen: 660 in Headern, 780 in Quelldateien. Die Tests sind mit 880 Zeilen größer als der Code, den sie prüfen.

Die Header unter `detail/` gehören nicht zur öffentlichen API. Sie liegen trotzdem unter `include/`, weil `client.h` und `server.h` Templates enthalten, die `protocol.h` brauchen. `connection.h` dagegen bindet nur Quelldateien ein: Die öffentlichen Header kennen `connection` lediglich als Vorwärtsdeklaration.

== Begriffe <kap-ueberblick-begriffe>

Die folgenden Begriffe kommen im ganzen Handbuch vor. @kap-grundlagen erklärt sie ausführlich.

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Begriff][Bedeutung],
    [msgpack], [Binäres Serialisierungsformat, „JSON in kompakt“. Jeder Wert beginnt mit einem Byte, das Typ und oft auch Länge angibt.],
    [msgpack-rpc], [RPC-Protokoll auf msgpack. Drei Nachrichten: Anfrage, Antwort, Benachrichtigung, jede ein msgpack-Array.],
    [msgid], [Nachrichten-ID. Eine Zahl, die eine Antwort ihrer Anfrage zuordnet.],
    [`io_context`], [Die Ereignisschleife von Asio. Threads, die `run()` aufrufen, führen ihre Handler aus.],
    [Executor], [Beschreibt, wo und wie ein Stück Arbeit läuft, etwa „auf diesem `io_context`“.],
    [Strand], [Ein Executor, der seine Arbeit nie gleichzeitig ausführt, auch wenn mehrere Threads den `io_context` betreiben. Ersetzt Locks.],
    [Coroutine], [Eine Funktion, die sich mit `co_await` unterbrechen und später fortsetzen lässt. Bei Asio hat sie den Rückgabetyp `awaitable<T>`.],
    [`co_spawn`], [Startet eine Coroutine auf einem Executor und meldet ihr Ende über ein Completion Token.],
    [Completion Token], [Ein Argument, das bestimmt, wie eine asynchrone Operation ihr Ende meldet: Callback, Future, Awaitable.],
    [Handler], [Bei Asio: eine Funktion, die aufgerufen wird, wenn eine Operation fertig ist. Bei `remote`: die Funktion, die der Server für eine Prozedur registriert.],
    [Zone], [Arena-Speicher von msgpack. Ein zerlegtes msgpack-Objekt liegt in einer Zone und ist nur gültig, solange sie lebt.],
    [`object_handle`], [Ein msgpack-Objekt zusammen mit der Zone, die es besitzt.],
  ),
  caption: [Begriffe.],
)

== Wie dieses Handbuch aufgebaut ist

@kap-grundlagen erklärt msgpack, msgpack-rpc und die Teile von Asio, auf denen `remote` steht. @kap-architektur zeigt die Schichten und Objekte. Die Kapitel 4 bis 7 gehen die Teile von unten nach oben durch: Protokoll, Verbindung, Client, Server. Die Kapitel 8 bis 11 nehmen Querschnittsthemen auf: Nebenläufigkeit, Lebensdauer und Speicher, Fehler, C++-Techniken. @kap-werkzeuge beschreibt Build, Tests und CI. @kap-entscheidungen sammelt alle Entscheidungen und Funde zum Nachschlagen, @kap-ausblick die Grenzen und was sich als Nächstes bauen ließe.

Jedes Kapitel endet mit Verständnisfragen. Die Antworten stehen in @kap-antworten. Wer `remote` erklären können will, beantwortet die Fragen am besten zuerst laut und ohne nachzusehen.

Kästen heben drei Arten von Aussagen hervor: *Merke* für den Kern eines Abschnitts, *Vorsicht* für Stellen, an denen man leicht falsch liegt, und *Zum Erklären* für eine Formulierung, die sich so im Gespräch verwenden lässt. Kästen mit dem Titel *Entscheidung* beschreiben eine Entwurfsentscheidung: die Lage, die Möglichkeiten, die Wahl und wo sie im Code oder in den Tests zu sehen ist.

#fragen(
  [Was prüft der Compiler bei `remote`, und was wird erst zur Laufzeit geprüft?],
  [Welche drei Schichten durchläuft ein Aufruf auf jeder Seite?],
  [Warum braucht `remote` keine IDL und keinen Codegenerator?],
  [Wozu dient die Nachrichten-ID?],
  [Warum liegen die Header unter `detail/` im öffentlichen Include-Verzeichnis?],
)
