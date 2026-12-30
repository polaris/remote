#import "../../vorlage.typ": *

= Build, Tests und Werkzeuge <kap-werkzeuge>

Dieses Kapitel beschreibt, wie `remote` gebaut, geprüft und verteilt wird: die Abhängigkeiten, CMake und Conan, die Teststrategie, die Sanitizer, clang-tidy und die CI.

== Abhängigkeiten

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Abhängigkeit][Version][Wofür],
    [C++20-Compiler], [GCC, Clang, Apple Clang, MSVC], [Coroutinen, `consteval`, benannte Initialisierer, heterogene Suche],
    [Boost], [≥ 1.85, nur Header], [Asio, System, Scope],
    [msgpack-cxx], [über Conan], [Format, Unpacker, Zonen],
    [Catch2], [3], [Tests],
    [CMake], [≥ 3.24], [Build],
    [Conan, clang-tidy], [fest in `requirements.txt`], [Abhängigkeiten, statische Analyse],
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

#vorsicht[Eine `.venv` hängt am Python, mit dem sie angelegt wurde. Aktualisiert der Paketmanager dieses Python, zeigen die Skripte in `.venv/bin` ins Leere, und `conan` oder `clang-tidy` starten nicht mehr. Dann hilft nur, die Umgebung neu anzulegen. Verlangt die globale Conan-Konfiguration Ninja als Generator (`tools.cmake.cmaketoolchain:generator`), muss Ninja installiert sein; `pip install ninja` in der `.venv` genügt.]

== CMake

Die Bibliothek ist ein Ziel `remote` mit dem Alias `remote::remote`. Öffentlich hängt sie an `Boost::headers`, `msgpack-cxx` und `Threads::Threads`, weil ihre Header diese einbinden. Die Einstellungen für die eigenen Ziele, also Warnungen, Sanitizer und `BOOST_ASIO_NO_DEPRECATED`, stecken in einem Schnittstellen-Ziel `remote_project_options`, das nur innerhalb des Builds gilt und nicht an Nutzer weitergegeben wird.

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Option][Voreinstellung][Wirkung],
    [`REMOTE_BUILD_TESTS`], [an, wenn Hauptprojekt], [Catch2-Tests bauen],
    [`REMOTE_BUILD_EXAMPLES`], [an, wenn Hauptprojekt], [`kv_server`, `kv_client` und den Stresstest bauen],
    [`REMOTE_SANITIZERS`], [leer], [z. B. `address,undefined` oder `thread`],
    [`REMOTE_WARNINGS_AS_ERRORS`], [aus], [Warnungen und Befunde von clang-tidy als Fehler; in der CI an],
    [`REMOTE_CLANG_TIDY`], [aus], [clang-tidy beim Übersetzen jeder Datei],
  ),
  caption: [CMake-Optionen.],
)

„Wenn Hauptprojekt“ heißt `PROJECT_IS_TOP_LEVEL`: Bindet ein anderes Projekt `remote` mit `add_subdirectory` oder `FetchContent` ein, baut es Tests und Beispiele nicht mit. `cmake --install` installiert eine Paketkonfiguration, mit der `find_package(remote CONFIG)` auch ohne Conan funktioniert. Die Version ist mit `SameMinorVersion` gekennzeichnet: 0.3.x ist mit 0.3.0 verträglich, 0.2.x nicht. Deshalb ist der Sprung auf 0.3.0 mit den geänderten Grenzen und `consteval` wichtig (`CHANGELOG.md`).

== Conan

`conanfile.py` beschreibt `remote` als statische Bibliothek. Boost wird nur mit Headern angefordert (`boost/*:header_only`). `conan create .` baut das Paket und führt `test_package` aus, ein kleines Programm, das `find_package(remote)` benutzt und einen Aufruf über die Schleife macht. Damit ist geprüft, dass ein Nutzer das installierte Paket wirklich verwenden kann.

== Die Teststrategie <kap-werkzeuge-tests>

Die Tests sind in zwei Dateien aufgeteilt, nach der Schicht, die sie prüfen:

- *`test_protocol.cpp`* prüft das Packen und Zerlegen ohne Netz: Nachrichten machen die Rundreise durch das Format, Fehlerobjekte werden richtig gedeutet, kaputte Nachrichten abgelehnt.
- *`test_client_server.cpp`* prüft Client und Server zusammen, über eine echte TCP-Verbindung auf der Loopback-Schnittstelle.

=== Die Fixture

#auszug("tests/test_client_server.cpp", "struct fixture {", bis: "        server.start();")

Die Fixture legt einen Server auf einem freien Port an, registriert alle Testprozeduren und einen Client. Alles läuft auf einem `io_context` mit einem Thread, dem Test-Thread selbst. Das macht die meisten Tests deterministisch: Es gibt keine Parallelität, nur Verschränkung.

Die Hilfsfunktion `run` führt eine Coroutine aus, bis sie fertig ist:

#auszug("tests/test_client_server.cpp", "    T run(asio::awaitable<T> task) {", davor: 1)

`run_for(test_timeout)` begrenzt jeden Test auf 10 Sekunden. Ein Fehler, der einen Test hängen ließe, etwa ein Aufruf, der nie aufwacht, wird so zu einem Fehlschlag mit „test timed out“ statt zu einer CI, die bis zu ihrem eigenen Zeitlimit wartet.

=== Bytes von Hand

Manche Fälle lassen sich mit dem Client nicht erzeugen, weil er nur gültige Nachrichten schickt. `send_raw` öffnet einen eigenen Socket, schreibt beliebige Bytes und wartet, bis der Server die Verbindung schließt:

#auszug("tests/test_client_server.cpp", "boost::system::error_code send_raw(fixture &f, const std::vector<std::uint8_t> &bytes) {")

Damit prüfen die Tests die Grenzen: Köpfe, die zu viele Elemente ankündigen, zu tief verschachtelte Werte, Strings, die nie vollständig werden. Die Zahlen in diesen Tests sind klein gewählt. Ein Kopf, der Milliarden Elemente ankündigt, könnte auf Linux an `bad_alloc` scheitern, was die Verbindung ebenfalls schließt und eine fehlende Grenze verdecken würde.

=== Zugriff auf Interna

`client.h` erklärt eine Struktur `detail::client_test_access` zum Freund, definiert sie aber nicht. Nur die Tests definieren sie und können darüber den Zähler der msgid setzen, um einen Überlauf nachzustellen. Im Nutzercode existiert die Struktur nicht.

=== Was die Tests abdecken

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Bereich][Beispiele für Tests],
    [Grundfunktion], [Ergebnis des Handlers, eigene Strukturen, `optional`, `tuple`, Callbacks, Voreinstellung des Tokens, Verbinden über Hostnamen],
    [Fehler], [unbekannte Prozedur, falsche Argumente, falscher Ergebnistyp, Ausnahme mit Meldung, nicht verbunden],
    [Nebenläufigkeit], [Antworten asynchroner Handler in der Reihenfolge ihres Endes, viele Aufrufe im Pipelining, blockierende Aufrufe von vielen Threads],
    [Registrierung], [doppelte Prozedur, zweiter Start, Prozedur nach dem Start],
    [Grenzen], [zu große Nachricht, gestreamter zu großer Wert, zu viele Elemente, zu tiefe Verschachtelung, Untergrenze 4, Grenzen auf dem Client, große Werte über der Schwelle],
    [Abbruch und Fristen], [späte Antworten nach Abbruch und nach Ablauf, Schließen des Clients, Stoppen des Servers, Fristen, `with_timeout`, Abbruch meldet nicht `timed_out`],
    [Robustheit], [fehlerhafte Eingabe schließt nur die eine Verbindung, Neuverbinden, belegte msgid],
  ),
  caption: [Abdeckung der 51 Tests (Stand 0.3.0).],
)

#merke[Ein Test beweist erst etwas, wenn man ihn ohne die Korrektur hat scheitern sehen. Bei jeder neuen Grenze wurde der Test einmal gegen den Code ohne Grenze laufen gelassen. Beim Brechen von Code zu diesem Zweck muss der Build sicher neu übersetzen: `make` vergleicht unter macOS Zeitstempel nur auf die Sekunde genau.]

== Sanitizer

Mit `REMOTE_SANITIZERS` baut CMake die eigenen Ziele mit `-fsanitize=…`. Am besten in einem eigenen Build-Verzeichnis, mit der Toolchain, die Conan erzeugt hat:

```sh
cmake -S . -B build/tsan -DCMAKE_TOOLCHAIN_FILE=build/Debug/generators/conan_toolchain.cmake \
      -DCMAKE_BUILD_TYPE=Debug -DREMOTE_SANITIZERS=thread
cmake --build build/tsan
cd build/tsan && TSAN_OPTIONS=halt_on_error=1 ctest --output-on-failure
```

- *AddressSanitizer und UndefinedBehaviorSanitizer* finden Zugriffe auf freigegebenen Speicher, Überläufe und undefiniertes Verhalten. Bei einer Bibliothek voller Lebensdauerfragen ist das die wichtigste Prüfung.
- *ThreadSanitizer* findet Datenwettläufe. `halt_on_error=1` hält beim ersten Wettlauf an; ohne die Option meldet TSan und läuft weiter, und der beschädigte Zustand kann den Test hängen lassen, statt ihn scheitern zu lassen.

== clang-tidy

`.clang-tidy` schaltet die Gruppen `bugprone`, `clang-analyzer`, `concurrency`, `cppcoreguidelines`, `misc`, `modernize`, `performance` und `readability` ein und einige Prüfungen gezielt ab. Zwei Abschaltungen sind inhaltlich wichtig:

- `cppcoreguidelines-avoid-capturing-lambda-coroutines` ist aus, weil fangende Lambda-Coroutinen an zwei Stellen sicher benutzt werden (@kap-lebensdauer-coroutinen).
- `cppcoreguidelines-avoid-const-or-ref-data-members` ist aus, weil `const`-Mitglieder wie `executor_` und `options_` die Unveränderlichkeit ausdrücken und die Klassen ohnehin weder kopierbar noch verschiebbar sind.

`cppcoreguidelines-avoid-reference-coroutine-parameters` bleibt an; die zwei Ausnahmen sind mit `NOLINT` und Begründung markiert. In der CI laufen alle Befunde als Fehler.

== Die CI

#figure(
  diagram(
    spacing: (5mm, 6mm),
    node-stroke: 0.6pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.7pt,
    node((2, 0), [*Push auf `master` oder Pull Request*], name: <t>, width: 60mm),
    node((0, 1), align(center)[Linux GCC], name: <a>, fill: hell(farbe.server), width: 22mm),
    node((1, 1), align(center)[Linux Clang], name: <b>, fill: hell(farbe.server), width: 22mm),
    node((2, 1), align(center)[macOS \ Apple Clang], name: <c>, fill: hell(farbe.server), width: 22mm),
    node((3, 1), align(center)[Windows \ MSVC], name: <d>, fill: hell(farbe.server), width: 22mm),
    node((4, 1), align(center)[Conan- \ Paket], name: <p>, fill: hell(farbe.api), width: 22mm),
    node((0.5, 2), align(center)[ASan + UBSan], name: <e>, fill: hell(farbe.fehler), width: 26mm),
    node((1.75, 2), align(center)[TSan \ #klein[`halt_on_error=1`]], name: <f>, fill: hell(farbe.fehler), width: 26mm),
    node((3, 2), align(center)[clang-tidy \ #klein[Befunde = Fehler]], name: <g>, fill: hell(farbe.client), width: 26mm),
    ..(<a>, <b>, <c>, <d>, <p>, <e>, <f>, <g>).map(n => edge(<t>, n, "-|>")),
  ),
  caption: [Die Jobs der CI. Alle bauen mit Warnungen als Fehlern und führen die Tests aus; der Paket-Job führt `conan create` aus.],
) <abb-ci>

Jeder Job installiert die festgelegten Werkzeuge, holt die Abhängigkeiten über Conan (mit Cache), konfiguriert mit `REMOTE_WARNINGS_AS_ERRORS=ON`, baut und testet. Bei MSVC heißt das Preset zum Konfigurieren `conan-default`, weil Visual Studio ein Generator mit mehreren Konfigurationen ist; Bauen und Testen laufen weiter über `conan-debug`.

== Die Dokumentation bauen

Handbuch und Tour sind Typst-Dokumente. Sie lesen die Quelldateien, deshalb muss das Repository die Wurzel sein:

```sh
typst compile --root . docs/handbuch/handbuch.typ
typst compile --root . docs/tour/tour.typ
```

Die Codeauszüge werden über Anker gefunden, nicht über Zeilennummern (`auszug` in `docs/vorlage.typ`). Verschiebt sich Code, folgen die Auszüge. Verschwindet ein Anker, bricht das Übersetzen mit einer Meldung ab, die Datei und Anker nennt. So bleibt die Dokumentation beim Code, oder sie lässt sich nicht mehr bauen.

#fragen(
  [Warum stecken Warnungen und Sanitizer in einem eigenen Schnittstellen-Ziel statt am Ziel `remote`?],
  [Wozu dient `test_package`?],
  [Warum laufen die meisten Tests auf einem `io_context` mit einem einzigen Thread?],
  [Warum gibt es `send_raw`, und warum sind die Zahlen in den Tests der Grenzen klein?],
  [Wie kommen die Tests an den Zähler der msgid, ohne dass Nutzercode es kann?],
  [Warum ist `halt_on_error=1` bei ThreadSanitizer wichtig?],
)
