#import "../../vorlage.typ": *

= Build, Tests und Werkzeuge <kap-werkzeuge>

Dieses Kapitel beschreibt, wie `remote` gebaut, geprüft und verteilt wird: die Abhängigkeiten, CMake und Conan, die Tests, die Sanitizer, das Fuzzing, den Benchmark, clang-tidy und die CI. Die Funde, die diese Werkzeuge gemacht haben, sammelt @kap-entscheidungen.

== Abhängigkeiten

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Abhängigkeit][Version][Wofür],
    [C++20-Compiler], [GCC, Clang, Apple Clang, MSVC], [Coroutinen, Concepts, Klassentypen als Template-Argumente, benannte Initialisierer, heterogene Suche],
    [Boost], [≥ 1.85, über Conan 1.91.0, nur Header], [Asio, System, Scope],
    [msgpack-cxx], [7.0.0], [Format, Unpacker, Zonen],
    [Catch2], [3.16.0], [Tests],
    [CMake], [≥ 3.24], [Build],
    [Conan, clang-tidy], [2.33.0 und 22.1.8, fest in `requirements.txt`], [Abhängigkeiten, statische Analyse],
    [Clang mit libFuzzer], [nur für die Fuzzer], [Fuzzing (@kap-werkzeuge-fuzzing)],
    [Typst], [mit fletcher und cetz], [Handbuch und Tour],
  ),
  caption: [Was `remote` braucht.],
)

Die Werkzeuge in Python sind in `requirements.txt` auf eine Version festgelegt und gehören in eine virtuelle Umgebung `.venv`. CMake nimmt clang-tidy bevorzugt von dort, damit lokal und in der CI dieselbe Version prüft.

```sh
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
conan install . --build=missing -s build_type=Debug -s compiler.cppstd=20
cmake --preset conan-debug
cmake --build --preset conan-debug
ctest --preset conan-debug
```

Unter Windows aktiviert `.venv\Scripts\activate` die Umgebung. Mit MSVC heißt das Preset zum Konfigurieren `conan-default`, weil Visual Studio ein Generator mit mehreren Konfigurationen ist; Bauen und Testen laufen weiter über `conan-debug`.

#vorsicht[Eine `.venv` hängt am Python, mit dem sie angelegt wurde. Aktualisiert der Paketmanager dieses Python, zeigen die Skripte in `.venv/bin` ins Leere, und `conan` oder `clang-tidy` starten nicht mehr. Dann hilft nur, die Umgebung neu anzulegen. Verlangt die globale Conan-Konfiguration Ninja als Generator (`tools.cmake.cmaketoolchain:generator`), muss Ninja installiert sein; `pip install ninja` in der `.venv` genügt.]

== CMake

Die Bibliothek ist ein Ziel `remote` aus 13 Quelldateien, mit dem Alias `remote::remote`. Öffentlich hängt sie an `Boost::headers`, `msgpack-cxx` und `Threads::Threads`, weil ihre Header diese einbinden. Die Einstellungen für die eigenen Ziele stecken in einem Schnittstellen-Ziel `remote_project_options`, das nur innerhalb des Builds gilt und nicht an Nutzer weitergegeben wird:

- `BOOST_ASIO_NO_DEPRECATED`, damit kein veraltetes Asio benutzt wird;
- die Warnungen: `-Wall -Wextra -Wpedantic -Wshadow -Wconversion -Wsign-conversion`, bei MSVC `/W4`, mit `REMOTE_WARNINGS_AS_ERRORS` als Fehler. MSVC bekommt außerdem `/bigobj`, weil die Tests von Client und Server mehr Abschnitte brauchen, als eine Objektdatei sonst fasst (F26 in @kap-entscheidungen);
- die Sanitizer und die Abdeckung, die libFuzzer leitet, beide weiter unten beschrieben.

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Option][Voreinstellung][Wirkung],
    [`REMOTE_BUILD_TESTS`], [an, wenn Hauptprojekt], [Catch2-Tests bauen],
    [`REMOTE_BUILD_EXAMPLES`], [an, wenn Hauptprojekt], [`kv_server`, `kv_client` und den Stresstest von `kv_store` bauen],
    [`REMOTE_BUILD_BENCHMARKS`], [aus], [`bench_calls` bauen (@kap-werkzeuge-benchmark)],
    [`REMOTE_SANITIZERS`], [leer], [z. B. `address,undefined` oder `thread`],
    [`REMOTE_WARNINGS_AS_ERRORS`], [aus], [Warnungen und Befunde von clang-tidy als Fehler; in der CI an],
    [`REMOTE_CLANG_TIDY`], [aus], [clang-tidy beim Übersetzen jeder Datei],
    [`REMOTE_BUILD_FUZZERS`], [aus], [die Fuzzer bauen und als Tests anmelden; ohne andere Angabe mit `address,undefined`],
    [`REMOTE_FUZZ_SECONDS`], [30], [wie lange jeder Fuzzer als Test läuft],
  ),
  caption: [CMake-Optionen.],
)

„Wenn Hauptprojekt“ heißt `PROJECT_IS_TOP_LEVEL`: Bindet ein anderes Projekt `remote` mit `add_subdirectory` oder `FetchContent` ein, baut es Tests und Beispiele nicht mit. `cmake --install` installiert eine Paketkonfiguration, mit der `find_package(remote CONFIG)` auch ohne Conan funktioniert. Die Version ist mit `SameMinorVersion` gekennzeichnet: 0.4.x ist mit 0.4.0 verträglich, 0.3.x nicht. 0.4.0 ändert die Schnittstelle an vielen Stellen, vom Namen im Typ einer Prozedur bis zum Kontext der Handler (`CHANGELOG.md`), und ist deshalb eine neue Nebenversion.

== Conan

`conanfile.py` beschreibt `remote` als statische Bibliothek in Version 0.4.0. Boost wird nur mit Headern angefordert (`boost/*:header_only`), Boost und msgpack-cxx mit `transitive_headers`, weil die öffentlichen Header sie einbinden; Catch2 ist nur eine Abhängigkeit für die Tests. Das Rezept baut die Tests mit und führt sie in `build()` aus, außer die Konfiguration setzt `tools.build:skip_test`. `package_info` meldet das Ziel `remote::remote` und unter Linux `pthread`.

`conan create .` baut das Paket, testet es und führt dann `test_package` aus, ein kleines Programm, das `find_package(remote)` benutzt und einen Aufruf über die Loopback-Schnittstelle macht. Damit ist geprüft, dass ein Nutzer das installierte Paket wirklich verwenden kann. Weil `conan create` mit der Voreinstellung des Profils baut, meist Release, ist der Paket-Job der CI auch der einzige, der die Tests optimiert übersetzt, unter Linux mit GCC. In einem solchen Build stürzte ein Test ab, dessen Coroutine ein temporäres Lambda überlebte (F22).

== Die Teststrategie <kap-werkzeuge-tests>

Die Tests sind nach dem Gegenstand auf zehn Dateien verteilt. Die unteren Schichten werden ohne Netz geprüft, Client, Server und Streams über echte Verbindungen.

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Datei][Tests][Was sie prüft],
    [`test_protocol.cpp`], [9], [Packen und Zerlegen ohne Netz: Rundreise durch das Format, Fehlerobjekte, Abbruchnachrichten, kaputte Nachrichten],
    [`test_procedure.cpp`], [3], [mit 83 `static_assert`s, was übersetzen darf und was nicht; Kopieren von `invocation`],
    [`test_error.cpp`], [5], [Meldungen, `std::format`, portable Bedingungen, `retryable` und `not_executed`],
    [`test_unique_function.cpp`], [4], [Aufruf, nur verschiebbare Objekte, genau eine Zerstörung],
    [`test_generator.cpp`], [7], [Generatoren ohne Netz: Reihenfolge, Trägheit, Ausnahmen, Zerstörung],
    [`test_transport.cpp`], [9], [Pipe, Unix-Domain-Sockets, Server ohne Endpunkt, Leeren der Warteschlange beim Schließen],
    [`test_client_server.cpp`], [76], [Client und Server über TCP: Aufrufe, Fehler, Grenzen, Gegendruck, Abbruch, Fristen, Kontext, Peers, Executoren, Allocatoren, sanftes Stoppen],
    [`test_stream.cpp`], [27], [Streams: Reihenfolge, Kredit, Abbruch, Zeitgrenzen, Peers, Ende der Verbindung],
    [`test_retry.cpp`], [15], [Wartezeiten, erneutes Senden, Wiederverbinden],
    [`test_introspection.cpp`], [3], [`remote.procedures` auf Server und Client],
    [`test_kv_store.cpp`], [1], [Stresstest des Beispiels, mit eigener Zeitgrenze von 60 Sekunden],
  ),
  caption: [Die Tests nach Dateien. `ctest` zählt 159 Tests, mit `REMOTE_BUILD_FUZZERS` 161.],
)

`catch_discover_tests` meldet jeden Testfall von Catch2 als eigenen Test bei CTest an, sodass `ctest -R` einzelne Fälle auswählen kann und die CI jeden Fehlschlag mit Namen zeigt.

=== Die Fixture

#auszug("tests/test_client_server.cpp", "struct fixture {", zeilen: 6)

Die Fixture legt einen Server auf einem freien Port der Loopback-Schnittstelle an, registriert alle Testprozeduren auf Server und Client, auch solche mit Kontext, mit Peers und auf einem Thread-Pool, und startet den Server.

#auszug("tests/test_client_server.cpp", "    asio::io_context io;", zeilen: 5)

Server, Client und Test laufen auf einem `io_context` mit einem Thread, dem Test-Thread selbst. Das macht die meisten Tests deterministisch: Es gibt keine Parallelität, nur Verschränkung. Nur die Handler auf dem Thread-Pool `pool` und die Tests, die ausdrücklich von vielen Threads aus aufrufen, verlassen diesen Thread. Die Hilfsfunktion `run` führt eine Coroutine aus, bis sie fertig ist:

#auszug("tests/test_client_server.cpp", "    T run(asio::awaitable<T> task) {", davor: 1)

`run_for(test_timeout)` begrenzt jeden Test auf 10 Sekunden. Ein Fehler, der einen Test hängen ließe, etwa ein Aufruf, der nie aufwacht, wird so zu einem Fehlschlag mit „test timed out“ statt zu einer CI, die bis zu ihrem eigenen Zeitlimit wartet. `test_stream.cpp` hat eine eigene Fixture nach demselben Muster. Dort verbindet eine Pipe Client und Server, damit `settle()` erkennen kann, wie weit ein Stream gekommen ist.

=== Bytes von Hand

Manche Fälle lassen sich mit dem Client nicht erzeugen, weil er nur gültige Nachrichten schickt. `send_raw` öffnet einen eigenen Socket, schreibt beliebige Bytes und wartet, bis der Server die Verbindung schließt:

#auszug("tests/test_client_server.cpp", "boost::system::error_code send_raw(fixture &f, const std::vector<std::uint8_t> &bytes) {")

Damit prüfen die Tests die Grenzen: Köpfe, die zu viele Elemente ankündigen, zu tief verschachtelte Werte, Strings, die nie vollständig werden (@kap-verbindung-grenzen). Die Zahlen in diesen Tests sind klein gewählt. Ein Kopf, der Milliarden Elemente ankündigt, könnte unter Linux an `bad_alloc` scheitern, was die Verbindung ebenfalls schließt und eine fehlende Grenze verdecken würde. Solche Köpfe sind Sache der Fuzzer, die eine große Speicheranforderung selbst als Fund melden.

=== Zugriff auf Interna

`client.h` erklärt eine Struktur `detail::client_test_access` zum Freund, definiert sie aber nicht. Nur die Tests definieren sie; im Nutzercode existiert sie nicht.

#auszug("tests/test_client_server.cpp", "struct client_test_access {")

Darüber setzen die Tests die Nachrichten-ID, die der nächste Aufruf zuerst versucht, um einen Überlauf und belegte IDs nachzustellen. Seit 0.4.0 vergibt die Sitzung die IDs auf dem Strand des Clients (@kap-sitzung-ausgehend). Deshalb setzt auch `set_next_msgid` die ID dort, mit `co_spawn` auf den Strand, statt von außen in den Zustand der Sitzung zu schreiben.

=== Prüfungen zur Übersetzungszeit

`test_procedure.cpp` hat nur drei Testfälle, aber 83 `static_assert`s. Ein requires-Ausdruck macht aus einem Aufruf, der nicht übersetzt, den Wert `false`, und ein `static_assert` prüft diesen Wert:

#auszug("tests/test_procedure.cpp", "concept callable_with =", davor: 1, zeilen: 1)
#auszug("tests/test_procedure.cpp", "// Arguments that convert without narrowing are accepted", zeilen: 6)

So ist geprüft, dass `add(1.5, 2)` nicht übersetzt, ohne dass ein Test daran scheitern müsste. Das Gleiche gilt für Handler, die nicht zur Prozedur passen, für Namen mit dem reservierten Präfix „remote.“, für Typen, die msgpack nicht serialisieren kann, und für Streams als Argumente. Es funktioniert nur, weil die Schnittstelle Bedingungen benutzt und keine `static_assert`s, die einen harten Fehler auslösen würden (@kap-techniken).

=== Was die Tests abdecken

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Bereich][Beispiele für Tests],
    [Grundfunktion], [Ergebnis des Handlers, eigene Strukturen, `optional`, `tuple`, Callbacks, Voreinstellung des Tokens, Verbinden über Hostnamen, Benachrichtigungen],
    [Fehler], [unbekannte Prozedur, falsche Argumente, falscher Ergebnistyp, Ausnahme mit Meldung, nicht verbunden, Bedingungen über Kategorien hinweg],
    [Grenzen und Gegendruck], [zu große Nachricht, zu viele Elemente, zu tiefe Verschachtelung, Untergrenze 4, Grenzen auf dem Client, `max_in_flight`, Ablehnung mit `overloaded`, ein Peer, der seine Antworten nicht liest],
    [Abbruch und Fristen], [späte Antworten nach Abbruch und Ablauf, Abbruch des Handlers auf der Gegenseite, partieller und totaler Abbruch, Abbruch und Antwort kreuzen sich, `with_timeout`, Zeitgrenzen],
    [Executoren und Allocatoren], [Fertigstellung auf dem zugeordneten Executor, Allocator des Handlers, Arbeit auf dem Executor des Handlers, synchrone Handler auf einem Thread-Pool],
    [Kontext und Peers], [Kontext eines Aufrufs, Rückrufe, gehaltene Peers, Gleichheit, Peer nach dem Ende der Verbindung],
    [Server], [sanftes Stoppen, Ablehnen während des Stoppens, Registrierung nach dem Start, Introspektion],
    [Streams], [Reihenfolge, Kredit und Fenster, Abbruch, Zeitgrenze je Element, Generator auf eigenem Executor, Ende der Verbindung, Elemente über den Kredit hinaus],
    [Wiederholen], [Wartezeiten, idempotente und nicht idempotente Aufrufe, `not_executed`, Höchstzahl der Versuche, Wiederverbinden],
    [Transporte], [Pipe, Unix-Domain-Sockets, Server ohne Endpunkt, Abbruch und Zerstörung wartender Operationen der Pipe],
    [Robustheit], [fehlerhafte Eingabe schließt nur die eine Verbindung, übersprungene und reservierte Nachrichten-IDs],
  ),
  caption: [Abdeckung der Tests (Stand 0.4.0).],
)

#merke[Ein Test beweist erst etwas, wenn man ihn ohne die Korrektur hat scheitern sehen. Bei jeder neuen Grenze wurde der Test einmal gegen den Code ohne Grenze laufen gelassen. Für Wettläufe gilt dasselbe: Den Wettlauf aus F21 meldete ThreadSanitizer unter Linux in einem bestehenden Test; ein neuer Test baut ihn mit einem Executor nach, der anhält, sobald er die Operation eingereiht hat, und scheitert ohne die Korrektur. Beim Brechen von Code zu diesem Zweck muss der Build sicher neu übersetzen: `make` vergleicht unter macOS Zeitstempel nur auf die Sekunde genau.]

== Sanitizer

Mit `REMOTE_SANITIZERS` baut CMake die eigenen Ziele mit `-fsanitize=…`. Am besten in einem eigenen Build-Verzeichnis, mit der Toolchain, die Conan erzeugt hat:

```sh
cmake -S . -B build/tsan -DCMAKE_BUILD_TYPE=Debug -DREMOTE_SANITIZERS=thread \
      -DCMAKE_TOOLCHAIN_FILE=build/Debug/generators/conan_toolchain.cmake
cmake --build build/tsan
cd build/tsan && TSAN_OPTIONS=halt_on_error=1 ctest --output-on-failure
```

#auszug("CMakeLists.txt", "if(REMOTE_SANITIZERS)", zeilen: 12, sprache: "cmake")

- *AddressSanitizer und UndefinedBehaviorSanitizer* finden Zugriffe auf freigegebenen Speicher, Überläufe und undefiniertes Verhalten. Bei einer Bibliothek voller Lebensdauerfragen ist das die wichtigste Prüfung. UBSan meldet von sich aus nur und läuft weiter, und ein Test, der in undefiniertes Verhalten lief, bestand trotzdem, auch in der CI. Mit `-fno-sanitize-recover=undefined` bricht der erste Fund das Programm ab (F30).
- *LeakSanitizer* gehört unter Linux zu ASan und meldet am Programmende Speicher, den niemand mehr erreicht. Apple Clang hat keinen LeakSanitizer. Den Zyklus aus Operation, Sitzung und Pipe (F20) fand deshalb erst die CI unter Linux.
- *ThreadSanitizer* findet Datenwettläufe. `halt_on_error=1` hält beim ersten Wettlauf an; ohne die Option meldet TSan und läuft weiter, und der beschädigte Zustand kann den Test hängen lassen, statt ihn scheitern zu lassen.

Builds mit Sanitizern definieren `BOOST_ASIO_DISABLE_SMALL_BLOCK_RECYCLING`. Asio hebt kleine freigegebene Blöcke sonst in einem Cache des Threads auf, um sie wiederzuverwenden. AddressSanitizer sähe sie nie freigegeben und könnte einen Zugriff nach der Freigabe nicht melden (F29). `remote` selbst nutzt diesen Cache für den Zustand seiner Aufrufe (@kap-client-strandop), also gerade für die Objekte, deren Lebensdauer am heikelsten ist.

== Fuzzing <kap-werkzeuge-fuzzing>

Die Tests prüfen Eingaben, die sich jemand ausgedacht hat. Ein Fuzzer erzeugt Eingaben, an die niemand gedacht hat. libFuzzer verändert Bytes zufällig, misst, welche Zweige des Codes eine Eingabe erreicht, und behält die Eingaben, die neuen Code erreichen. So tastet er sich in die Tiefe, statt blind zu raten. Das Ziel ist in `remote` der Code, der liest, was die Gegenseite schickt, denn nur dort bestimmt ein Fremder die Bytes.

#figure(
  diagram(
    spacing: (16mm, 8mm),
    node-stroke: 0.6pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.7pt,
    node((0, 0), align(center)[Seeds \ #klein[`fuzz/corpus`]], name: <seeds>, fill: hell(farbe.nutzer), width: 26mm),
    node((0, 1), align(center)[Wörterbuch \ #klein[`msgpack_rpc.dict`]], name: <dict>, fill: hell(farbe.nutzer), width: 26mm),
    node((1, 0.5), align(center)[libFuzzer \ #klein[verändert Bytes]], name: <lf>, fill: hell(farbe.akzent), width: 26mm),
    node((2, 0.5), align(center)[Harness \ #klein[Pipe, `receive`, `parse_message`]], name: <h>, fill: hell(farbe.protokoll), width: 32mm),
    node((1, 2), align(center)[Korpus \ #klein[im Build-Baum]], name: <korpus>, fill: hell(farbe.nutzer), width: 26mm),
    node((2, 2), align(center)[Fund \ #klein[`crash-…`, `oom-…`]], name: <fund>, fill: hell(farbe.fehler), width: 32mm),
    edge(<seeds>, <lf>, "-|>"),
    edge(<dict>, <lf>, "-|>"),
    edge(<lf>, <h>, "-|>", [Eingabe], label-side: left),
    edge(<h>, <lf>, "-|>", [Abdeckung], bend: 45deg, label-side: left),
    edge(<lf>, <korpus>, "-|>", klein[neuer Code], label-side: right),
    edge(<h>, <fund>, "-|>", klein[Sanitizer, Ausnahme, \ Speichergrenze], label-side: left),
  ),
  caption: [Wie ein Fuzzer arbeitet. Eingaben, die neuen Code erreichen, kommen in den Korpus und werden weiter verändert.],
)

=== Zwei Harnesses

Ein Harness ist die Funktion `LLVMFuzzerTestOneInput`, die libFuzzer mit jeder Eingabe aufruft. `fuzz/` hat zwei:

- *`fuzz_parse_message`* entpackt die Eingabe als einen msgpack-Wert und zerlegt ihn als Nachricht (@kap-protokoll-zerlegen). Für jede Benachrichtigung prüft es zusätzlich die Zerleger der Parameter von `remote.cancel`, `remote.credit` und `remote.item`, für jede Fehlerantwort die Umwandlung des Fehlerobjekts. Eigene, kleine Grenzen (64 Elemente, 4096 Bytes, Tiefe 32) halten msgpack davon ab, vorab Platz zu reservieren.
- *`fuzz_receive`* schreibt die Eingabe durch eine In-Memory-Pipe (@kap-verbindung-pipe) in eine Verbindung, die daraus Nachrichten liest, mit ihren eigenen Grenzen, und jede zerlegt, wie es eine Sitzung täte.

#auszug("fuzz/fuzz_receive.cpp", "int LLVMFuzzerTestOneInput(const std::uint8_t *data, std::size_t size) {")

Die ersten beiden Bytes bestimmen die Bühne. Das erste legt fest, wie viele Bytes die Pipe fasst, 1 bis 256: Mehr bekommt ein Lesevorgang nicht, und der Unpacker sieht Nachrichten, die an jeder Stelle geschnitten sind. Das zweite wählt die Grenzen der Verbindung, kleine, die Eingaben von wenigen Bytes erreichen, oder die voreingestellten.

Als Fund gilt dreierlei:

- was AddressSanitizer und UndefinedBehaviorSanitizer finden, unter denen die Fuzzer immer laufen;
- eine Ausnahme, die der Code nicht verspricht. `parse_message` verspricht nur `system_error` mit `protocol_error`, `receive` zusätzlich `message_too_large` und am Ende der Eingabe `eof`;
- eine Speicheranforderung über der Grenze von libFuzzer (`-malloc_limit_mb`, voreingestellt 2048 MB). Damit wird eine Nachricht von wenigen Bytes, die Gigabytes reservieren lässt, zum Fund, auch wenn die Maschine genug Speicher hätte.

=== Seeds, Wörterbuch und Korpus

Von leeren Eingaben aus müsste libFuzzer erst entdecken, wie eine Nachricht aussieht. `fuzz/seeds.py` schreibt deshalb gültige Nachrichten jeder Art als Startpunkte in `fuzz/corpus`: 13 für `fuzz_parse_message`, von der Anfrage bis zur Fehlerantwort in fremder Form, und vier für `fuzz_receive`, etwa alle Arten hintereinander, ein Stream und eine Folge, die nur ein Byte je Lesevorgang bekommt. Das Skript bringt einen eigenen kleinen Encoder für msgpack mit und braucht kein Paket.

Das Wörterbuch `fuzz/msgpack_rpc.dict` gibt libFuzzer Bausteine, die er sonst mühsam erraten müsste: die Anfänge der drei Nachrichtenarten (`94 00`, `94 01`, `93 02`), die Namen der Erweiterungen und die Köpfe von msgpack, darunter die, die Längen ankündigen.

#auszug("fuzz/CMakeLists.txt", "    add_test(NAME fuzz_${harness}", zeilen: 6, sprache: "cmake")

Als Test bekommt jeder Harness zwei Verzeichnisse. libFuzzer legt neue Eingaben im ersten ab, deshalb liegt es im Build-Baum, und die Seeds im Quellbaum bleiben unverändert. Auch Funde schreibt er dank `-artifact_prefix` in den Build-Baum.

=== Bauen und laufen lassen

Die Fuzzer brauchen Clang mit libFuzzer. CMake prüft das mit einem kleinen Programm, das mit `-fsanitize=fuzzer` linken muss, und bricht sonst mit einer Meldung ab. Bibliothek und Harnesses werden mit `-fsanitize=fuzzer-no-link` übersetzt, damit libFuzzer die Abdeckung auch im Code der Bibliothek misst; libFuzzer selbst linken nur die Harnesses. Unter Linux genügt das Clang der Distribution:

```sh
cmake -S . -B build/fuzz -DCMAKE_BUILD_TYPE=Debug \
      -DCMAKE_TOOLCHAIN_FILE=build/Debug/generators/conan_toolchain.cmake \
      -DCMAKE_CXX_COMPILER=clang++ -DREMOTE_BUILD_FUZZERS=ON
cmake --build build/fuzz
cd build/fuzz && ctest -R fuzz --output-on-failure
```

Apple Clang hat kein libFuzzer, das Clang von LLVM aus Homebrew schon. Mit dessen libc++ braucht msgpack-cxx 7.0.0 zusätzlich `-DCMAKE_CXX_FLAGS="-include type_traits"`, weil es `std::remove_volatile` benutzt, ohne `<type_traits>` einzubinden (F31). Länger als die Zeit des Tests fuzzt man, indem man einen Harness selbst startet, mit dem Verzeichnis für neue Eingaben zuerst und den Seeds danach:

```sh
build/fuzz/fuzz/fuzz_receive -dict=fuzz/msgpack_rpc.dict \
    build/fuzz/fuzz/corpus/receive fuzz/corpus/receive
```

Ein Fund hält den Harness an, und er schreibt die Eingabe in eine Datei `crash-…` oder `oom-…`. Mit dieser Datei als Argument läuft die Eingabe erneut; mit `-minimize_crash=1` verkleinert der Harness sie.

=== Die Gegenprobe

Ein Fuzzer, der nichts findet, beweist so wenig wie ein Test, den man nie hat scheitern sehen. Deshalb lief `fuzz_receive` einmal gegen den Code ohne die Grenzen für Elemente, die 0.3.0 eingeführt hatte (F1). Er fand den alten Fehler in einer Sekunde. Minimiert ist die Eingabe sieben Bytes lang:

#figure(
  bytes(
    ("ff", [Pipe fasst \ 256 Bytes], farbe.transport),
    ("a7", [wählt die \ Grenzen], farbe.transport),
    ("dd", [array 32], farbe.protokoll),
    ("6d", [„m“], farbe.fehler),
    ("65", [„e“], farbe.fehler),
    ("73", [„s“], farbe.fehler),
    ("73", [„s“], farbe.fehler),
  ),
  caption: [Die Eingabe, mit der `fuzz_receive` ohne die Grenzen für Elemente den Fehler von 0.3.0 findet.],
)

Die ersten beiden Bytes stellen die Bühne: eine Pipe für 256 Bytes und, mit `a7`, die voreingestellte Größe einer Nachricht; die Grenze für Elemente, die das Byte ebenfalls wählt, war ausgebaut. Dann beginnt die Nachricht. `dd` ist der Kopf eines Arrays mit 32 Bit langer Länge, und die vier Bytes danach, zufällig die ASCII-Zeichen „mess“, ergeben als Zahl 1~835~365~235 Elemente. msgpack reserviert für jedes ein `msgpack::object` von 24 Bytes, bevor es ein einziges gesehen hat, zusammen 44~048~765~640 Bytes, etwa 41 GiB. Seine Zone verdoppelt die Größe ihres Blocks, von 8 KiB an, bis der Platz reicht, und fordert damit 64 GiB auf einmal an. Fünf Bytes einer Nachricht verlangen also 64 GiB Speicher. Mit den Grenzen lehnt die Verbindung den Kopf ab, bevor msgpack reserviert (@kap-verbindung-grenzen).

=== Was die Fuzzer nicht sehen

- *Nur das Lesen:* Die Harnesses enden beim Zerlegen. Was die Sitzung mit gültigen, aber feindlichen Folgen von Nachrichten tut, mit Antworten auf fremde IDs, Krediten ohne Stream oder Fluten von `remote.cancel`, prüfen nur die Tests.
- *Kurze Läufe:* In der CI läuft jeder Fuzzer 60 Sekunden, lokal als Test 30. Das fängt Rückschritte, ersetzt aber kein langes Fuzzing, und der Korpus im Build-Baum geht mit dem Build-Verzeichnis verloren.
- *Eigene Grenzen:* `fuzz_parse_message` entpackt mit seinen eigenen kleinen Grenzen, nicht mit denen einer Verbindung; die prüft `fuzz_receive`.

== Benchmark <kap-werkzeuge-benchmark>

`bench/bench_calls.cpp` misst den Durchsatz von Aufrufen und von Elementen eines Streams über TCP auf der Loopback-Schnittstelle. Client und Server laufen auf eigenen `io_context`s mit je einem Thread. Jedes Szenario läuft auf einer eigenen Verbindung, mehrmals hintereinander, voreingestellt fünfmal, und die Ausgabe zeigt den Median und die Spanne.

#auszug("bench/bench_calls.cpp", "constexpr scenario scenarios[] = {")

Die Spalten sind der Name, die Zahl der gleichzeitigen Aufrufer mit je einem Aufruf oder Stream in Bearbeitung, die Aufrufe oder Elemente je Aufrufer, die Nutzlast, die `echo` zurückschickt (0 ruft `add` auf), und das Fenster eines Streams (0 macht Aufrufe statt eines Streams). Gebaut wird der Benchmark optimiert:

```sh
conan install . --build=missing -s build_type=Release -s compiler.cppstd=20
cmake --preset conan-release -DREMOTE_BUILD_BENCHMARKS=ON
cmake --build --preset conan-release
build/Release/bench/bench_calls 5
```

Absolute Zahlen hängen von der Maschine ab. Der Benchmark dient dazu, zwei Stände auf derselben Maschine zu vergleichen. Der Commit des sammelnden Schreibens nennt deshalb Mediane aus fünf Läufen, abwechselnd mit dem alten und dem neuen Stand, damit eine Maschine, die sich zwischendurch erwärmt oder anderweitig beschäftigt ist, beide Stände gleich trifft.

#figure(
  table(
    columns: (1fr, auto, auto),
    align: (left, right, right),
    table.header[Szenario][vorher][nachher],
    [sequential, 1 call in flight], [30~378], [30~649],
    [pipelined, 64 calls in flight], [37~765], [211~654],
    [pipelined, 16 calls of 64 KiB], [19~013], [29~290],
  ),
  caption: [Aufrufe pro Sekunde vor und nach dem sammelnden Schreiben (Gather-Write), Median aus fünf abwechselnden Läufen (Commit e09122b).],
)

Ein Aufruf nach dem anderen gewinnt nichts, denn dann liegt nie mehr als eine Nachricht in der Warteschlange. Mit 64 Aufrufen in Bearbeitung gehen alle Nachrichten, die sich während eines Schreibvorgangs angesammelt haben, in einem einzigen Schreibvorgang hinaus, und der Durchsatz steigt auf das 5,6-Fache (@kap-verbindung-senden). Weitere Messungen aus den Commits:

- *Streams:* Mit einem Fenster von 1 wartet jedes Element auf seinen Kredit, etwa 22~000 Elemente pro Sekunde. Mit 16 oder 256 gewährt der Leser Kredit in Schüben, 60~000 bis 75~000 Elemente pro Sekunde (@kap-streams-kredit).
- *`any_stream`:* Die Typlöschung kostet andere Ströme als TCP etwa fünf Prozent des Durchsatzes kleiner Aufrufe; TCP behält seine Geschwindigkeit (@kap-techniken).
- *Work Guard:* Die Korrektur von F21, die den Executor des Handlers beschäftigt hält, zeigt keinen messbaren Unterschied.

== clang-tidy

`.clang-tidy` schaltet die Gruppen `bugprone`, `clang-analyzer`, `concurrency`, `cppcoreguidelines`, `misc`, `modernize`, `performance` und `readability` ein und einige Prüfungen gezielt ab, darunter die zu magischen Zahlen, kurzen Namen und nachgestellten Rückgabetypen. Zwei Abschaltungen sind inhaltlich wichtig:

- `cppcoreguidelines-avoid-capturing-lambda-coroutines` ist aus, weil das Beispiel und die Tests fangende Lambda-Coroutinen sicher benutzen, 34-mal, in der Bibliothek selbst keine. Die Regel dafür erklärt @kap-lebensdauer-coroutinen. Was passiert, wenn man sie verletzt, zeigte F22.
- `cppcoreguidelines-avoid-const-or-ref-data-members` ist aus, weil `const`-Member wie `executor_` und `strand_` von `client_impl` die Unveränderlichkeit ausdrücken und die Klassen ohnehin nur über `shared_ptr` gehalten werden.

`cppcoreguidelines-avoid-reference-coroutine-parameters` bleibt an. In der Bibliothek gibt es keine Ausnahme mehr; in Tests und Beispiel sind die wenigen mit `NOLINT` und Begründung markiert. Auch sonst nennen die meisten `NOLINT` ihren Grund: ein leerer `catch` in einem Destruktor, der nicht werfen darf; das Token, das `async_compose` selbst weiterreicht; die Member des Promise-Typs, die nicht `static` sein sollen. Einer ist ein Fehlalarm des statischen Analysators: Gegen libstdc++ meldet er in `async_call`, der Puffer der Argumente gehe verloren, weil er beim Verfolgen der Verschiebungen in `async_compose` aufgibt. LeakSanitizer findet in denselben Aufrufen nichts (F28). Einen zweiten Fehlalarm meldet der Analysator in Asios typgelöschtem Handler, wenn er den Weg eines Schreibvorgangs über eine Pipe von einer Funktion der Testdatei aus verfolgt. Die Testströme, deren Operationen scheitern oder werfen, stehen deshalb in einem Header, `tests/faulty_streams.h`, und die Tests schreiben ihre rohen Anfragen aus Coroutinen. Jeder `NOLINT` nennt einen Check, den `.clang-tidy` einschaltet. Zwei nannten Checks aus `google-*` und `hicpp-*` und unterdrückten also nichts; seit F40 sagt dort ein schlichter Kommentar, warum der Konstruktor implizit ist.

`HeaderFilterRegex` beschränkt die Befunde auf die eigenen Header; die Pakete in `.conan2` sind ausgenommen. In der CI laufen alle Befunde als Fehler.

== Die CI

#figure(
  diagram(
    spacing: (5mm, 6mm),
    node-stroke: 0.6pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.7pt,
    node((2, 0), align(center)[*Push auf `master`* \ #klein[oder Pull Request]], name: <t>, width: 25mm),
    node((0, 1), align(center)[Linux \ #klein[GCC]], name: <a>, fill: hell(farbe.server), width: 25mm),
    node((1, 1), align(center)[Linux \ #klein[Clang]], name: <b>, fill: hell(farbe.server), width: 25mm),
    node((2, 1), align(center)[macOS \ #klein[Apple Clang]], name: <c>, fill: hell(farbe.server), width: 25mm),
    node((3, 1), align(center)[Windows \ #klein[MSVC]], name: <d>, fill: hell(farbe.server), width: 25mm),
    node((4, 1), align(center)[Conan-Paket \ #klein[`conan create`]], name: <p>, fill: hell(farbe.api), width: 25mm),
    node((0.5, 2), align(center)[ASan + UBSan \ #klein[UBSan bricht ab]], name: <e>, fill: hell(farbe.fehler), width: 27mm),
    node((1.5, 2), align(center)[TSan \ #klein[`halt_on_error=1`]], name: <f>, fill: hell(farbe.fehler), width: 27mm),
    node((2.5, 2), align(center)[clang-tidy \ #klein[Befunde = Fehler]], name: <g>, fill: hell(farbe.client), width: 27mm),
    node((3.5, 2), align(center)[Fuzzing \ #klein[je 60 s]], name: <z>, fill: hell(farbe.fehler), width: 27mm),
    ..(<a>, <b>, <c>, <d>, <p>, <e>, <f>, <g>, <z>).map(n => edge(<t>, n, "-|>")),
  ),
  caption: [Die neun Jobs der CI. Alle bauen mit Warnungen als Fehlern und führen die Tests aus; der Paket-Job führt `conan create` aus, der Fuzzing-Job nach den Tests die beiden Fuzzer.],
) <abb-ci>

Acht Jobs teilen sich eine Matrix mit denselben Schritten: die festgelegten Werkzeuge installieren, die Abhängigkeiten über Conan holen (mit Cache), mit `REMOTE_WARNINGS_AS_ERRORS=ON` und den Optionen des Jobs konfigurieren, bauen, testen. Die Sanitizer, clang-tidy und die Fuzzer laufen mit Clang unter Linux. Ein fehlgeschlagener Job bricht die anderen nicht ab (`fail-fast: false`), damit ein Fehler unter Windows nicht verdeckt, ob Linux grün ist. Jeder Job hat 20 Minuten, der Paket-Job 30.

Die Vielfalt zahlt sich aus. Etliche Funde von 0.4.0 zeigten sich nur auf einer Plattform: die Eigenheiten von MSVC bei konstanten Initialisierern und Lambdas (F24, F25), das Limit der Abschnitte einer Objektdatei (F26), `reuse_address` unter Windows (F27), das Leck, das nur LeakSanitizer unter Linux sieht (F20), der Wettlauf, den TSan fand (F21), und der Absturz im optimierten Build mit GCC (F22).

== Die Dokumentation bauen

Handbuch und Tour sind Typst-Dokumente. Sie lesen die Quelldateien, deshalb muss das Repository die Wurzel sein:

```sh
typst compile --root . docs/handbuch/handbuch.typ
typst compile --root . docs/tour/tour.typ
python3 docs/tour/codetour.py
```

Das Skript erzeugt aus den Schritten der Tour die CodeTour für VS Code in `.tours/`. Die Codeauszüge werden über Anker gefunden, nicht über Zeilennummern (`auszug` in `docs/vorlage.typ`). Verschiebt sich Code, folgen die Auszüge. Verschwindet ein Anker, bricht das Übersetzen mit einer Meldung ab, die Datei und Anker nennt; ebenso bricht `codetour.py` ab. So bleibt die Dokumentation beim Code, oder sie lässt sich nicht mehr bauen.

#fragen(
  [Warum stecken Warnungen, Sanitizer und die Abdeckung für libFuzzer in einem eigenen Schnittstellen-Ziel statt am Ziel `remote`?],
  [Wozu dient `test_package`, und was unterscheidet den Build des Paket-Jobs von dem der übrigen Jobs?],
  [Warum laufen die meisten Tests auf einem `io_context` mit einem einzigen Thread?],
  [Wie prüft `test_procedure.cpp`, dass ein Aufruf _nicht_ übersetzt?],
  [Warum bricht UBSan in `remote` beim ersten Fund ab, und warum schalten Builds mit Sanitizern das Recycling kleiner Blöcke ab?],
  [Was zählt bei den Fuzzern als Fund, und wozu dienen die ersten beiden Bytes einer Eingabe von `fuzz_receive`?],
  [Wie werden die sieben Bytes `ff a7 dd 6d 65 73 73` zu einer Anforderung von 64 GiB, und was beweist die Gegenprobe?],
  [Warum werden Messungen mit dem Benchmark als Mediane abwechselnder Läufe verglichen, und warum gewinnt nur das Szenario mit 64 Aufrufen in Bearbeitung so stark durch das sammelnde Schreiben?],
)
