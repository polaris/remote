#import "../../../vorlage.typ": *

== Zu Kapitel 15: Build, Tests und Werkzeuge <antworten-15>

#fa(1)[Warum stecken Warnungen, Sanitizer und die Abdeckung für libFuzzer in einem eigenen Schnittstellen-Ziel statt am Ziel `remote`?][
Sie gelten für die eigenen Ziele, also Bibliothek, Tests, Beispiele, Fuzzer und Benchmark, aber nicht für Nutzer. Hingen `-Werror` oder `-fsanitize` öffentlich an `remote`, würde ein Projekt, das `remote` einbindet, mit diesen Einstellungen bauen und vielleicht an Warnungen in seinem eigenen Code scheitern. `remote` linkt `remote_project_options` nur `PRIVATE` und nur im Build-Interface, deshalb wird es nicht exportiert.
]

#fa(2)[Wozu dient `test_package`, und was unterscheidet den Build des Paket-Jobs von dem der übrigen Jobs?][
`test_package` prüft, dass ein Nutzer das installierte Paket wirklich verwenden kann: `find_package(remote)`, linken und einen Aufruf über die Loopback-Schnittstelle machen. Der Paket-Job baut mit der Voreinstellung des Profils, meist Release, die übrigen Jobs mit Debug. Er ist damit der einzige, der die Tests optimiert übersetzt und ausführt. In einem solchen Build mit GCC zeigte sich der hängende Capture aus F22.
]

#fa(3)[Warum laufen die meisten Tests auf einem `io_context` mit einem einzigen Thread?][
Dann gibt es keine Parallelität, nur Verschränkung, und die Reihenfolge der Ereignisse hängt allein vom Code ab. Die Tests sind dadurch fast deterministisch und ihre Fehlschläge reproduzierbar. Wo es um Threads geht, etwa bei Handlern auf einem Thread-Pool oder bei blockierenden Aufrufen von vielen Threads, nehmen die Tests sie ausdrücklich hinzu, und ThreadSanitizer prüft diese Fälle in der CI.
]

#fa(4)[Wie prüft `test_procedure.cpp`, dass ein Aufruf _nicht_ übersetzt?][
Ein Concept mit requires-Ausdruck, etwa `callable_with` oder `registrable`, formuliert den Aufruf. Übersetzt er nicht, ist der requires-Ausdruck falsch statt ein Fehler, und `static_assert(!callable_with<…>)` prüft genau das. Das geht nur, weil die Schnittstelle solche Fehler über Bedingungen und Überladungsauflösung meldet. Ein `static_assert` im Rumpf wäre ein harter Fehler, den kein requires-Ausdruck abfängt.
]

#fa(5)[Warum bricht UBSan in `remote` beim ersten Fund ab, und warum schalten Builds mit Sanitizern das Recycling kleiner Blöcke ab?][
UBSan meldet von sich aus nur und lässt das Programm weiterlaufen. Ein Test, der in undefiniertes Verhalten lief, bestand trotzdem, auch in der CI. `-fno-sanitize-recover=undefined` macht jeden Fund zu einem Abbruch und damit zu einem Fehlschlag. Asio hebt kleine freigegebene Blöcke in einem Cache des Threads auf, um sie wiederzuverwenden. AddressSanitizer sähe sie nie freigegeben und könnte einen Zugriff nach der Freigabe nicht melden. Weil `remote` den Zustand seiner Aufrufe ohne eigenen Allocator gerade so anlegt, wären Fehler in diesem Zustand sonst unsichtbar.
]

#fa(6)[Was zählt bei den Fuzzern als Fund, und wozu dienen die ersten beiden Bytes einer Eingabe von `fuzz_receive`?][
Als Fund zählt, was AddressSanitizer und UndefinedBehaviorSanitizer finden, jede Ausnahme, die der Code nicht verspricht, und eine Speicheranforderung über `-malloc_limit_mb`. `parse_message` verspricht nur `system_error` mit `protocol_error`, `receive` zusätzlich `message_too_large` und am Ende der Eingabe `eof`. Das erste Byte legt fest, wie viele Bytes die Pipe fasst, 1 bis 256, sodass Nachrichten an jeder Stelle geschnitten ankommen. Das zweite wählt die Grenzen der Verbindung, kleine, die Eingaben von wenigen Bytes erreichen, oder die voreingestellten.
]

#fa(7)[Wie werden die sieben Bytes `ff a7 dd 6d 65 73 73` zu einer Anforderung von 64 GiB, und was beweist die Gegenprobe?][
`ff` und `a7` stellen die Pipe auf 256 Bytes und wählen die Grenzen. `dd` ist der Kopf eines Arrays mit 32 Bit langer Länge, und die vier Bytes danach ergeben 1~835~365~235 Elemente. msgpack reserviert dafür vorab je 24 Bytes, gut 41 GiB; seine Zone verdoppelt ihren Block von 8 KiB an, bis er reicht, und fordert 64 GiB an. Die Gegenprobe lief gegen den Code ohne die Grenzen für Elemente und fand diesen alten Fehler (F1) in einer Sekunde. Sie beweist, dass der Fuzzer diese Art von Fehler tatsächlich findet. Erst dadurch bedeutet es etwas, dass er mit den Grenzen nichts findet.
]

#fa(8)[Warum werden Messungen mit dem Benchmark als Mediane abwechselnder Läufe verglichen, und warum gewinnt nur das Szenario mit 64 Aufrufen in Bearbeitung so stark durch das sammelnde Schreiben?][
Messungen schwanken mit Last und Temperatur der Maschine. Der Median ist unempfindlich gegen Ausreißer, und abwechselnde Läufe verteilen eine Störung auf beide Stände statt auf einen. Das sammelnde Schreiben fasst zusammen, was sich während eines Schreibvorgangs angesammelt hat. Mit einem Aufruf in Bearbeitung liegt nie mehr als eine Nachricht in der Warteschlange. Mit 64 gehen viele Nachrichten in einem einzigen Schreibvorgang hinaus, die Zahl der Systemaufrufe sinkt, und der Durchsatz steigt auf das 5,6-Fache.
]
