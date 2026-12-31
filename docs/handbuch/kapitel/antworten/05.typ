#import "../../../vorlage.typ": *

== Zu Kapitel 5: Verbindung <antworten-5>

#fa(1)[Warum zerlegt `receive()` zuerst und liest erst danach?][
Ein Lesevorgang kann mehrere Nachrichten liefern. Die übrigen liegen im Puffer des Unpackers. Läse `receive()` zuerst, würde es auf neue Bytes warten, obwohl eine fertige Nachricht bereitliegt, womöglich für immer, wenn die Gegenseite auf die Antwort zu genau dieser Nachricht wartet.
]

#fa(2)[Warum sind Unpacker und `message_size_` Mitglieder der Klasse und keine lokalen Variablen?][
Der Unpacker merkt sich den Stand einer halb zerlegten Nachricht und hält übrig gebliebene Bytes. Beides muss die einzelnen Aufrufe von `receive()` überdauern. `message_size_` gehört zu diesem Stand und muss mit ihm übereinstimmen.
]

#fa(3)[Wozu dient `pending`, und warum ist es null, wenn die Nachricht vollständig ist?][
Bei `str`, `bin` und `ext` verbraucht der Unpacker erst den Kopf und wartet auf die ganze Nutzlast; die schon gepufferten Bytes tauchen nicht in der Differenz von `nonparsed_size()` auf. `pending` zählt sie mit, damit ein großer Wert, der stückweise ankommt, die Grenze nicht umgeht. Ist die Nachricht vollständig, gehören die restlichen Bytes im Puffer schon zur nächsten Nachricht.
]

#fa(4)[Wie konnten fünf Bytes den Unpacker 96 GiB anfordern lassen, und warum reicht eine Grenze für die Elementzahl, die aus der Nachrichtengröße abgeleitet ist, nicht aus?][
`dd ff ff ff ff` ist der Kopf eines Arrays mit $2^32 - 1$ Elementen. msgpack fordert Speicher für alle Elemente an, sobald es den Kopf liest, rund vier Milliarden mal 24 Bytes. Eine Grenze aus der Nachrichtengröße allein hilft nicht, weil Köpfe verschachtelt sein können: Jede Ebene kostet nur ihre wenigen Bytes und fordert erneut für alle angekündigten Elemente an. Die Anforderung wächst mit Tiefe mal Elementzahl, deshalb gibt es `max_elements` und die feste Tiefe 32.
]

#fa(5)[Was sieht der Aufrufer, wenn die andere Seite seine Nachricht wegen ihrer Größe ablehnt, und warum?][
Einen Transportfehler wie `eof` oder `connection_reset`, für alle seine Aufrufe auf dieser Verbindung. Die lesende Seite hat aus der abgelehnten Nachricht keine msgid, kann also keine Fehlerantwort schicken, und der Rest der Nachricht steckt noch im Strom. Sie beendet ihre Sitzung und schließt die Verbindung. Nur ihre eigenen wartenden Aufrufe scheitern mit `message_too_large`; so sieht ein Client eine zu große Antwort.
]

#fa(6)[Warum verweisen nur Werte ab 64 KiB in den Lesepuffer?][
Ein Verweis hält den ganzen Puffer fest, solange die Nachricht lebt. Bei kleinen Werten wäre das ein Vielfaches ihrer Größe. Ab der Größe eines Lesevorgangs ist der festgehaltene Puffer höchstens ein kleines Vielfaches des Werts. Kleine Werte zu kopieren ist billig, weil die Umwandlung in die Argumenttypen ohnehin kopiert.
]

#fa(7)[Warum darf auf einem Strom nur ein Schreibvorgang gleichzeitig laufen, und wie gehen trotzdem viele Nachrichten auf einmal hinaus?][
`async_write` besteht aus mehreren `async_write_some`. Zwei gleichzeitige können ihre Teile verschränken, und auf der Leitung lägen Bruchstücke zweier Nachrichten durcheinander. Deshalb sammelt `send()` in `queue_`, solange geschrieben wird. Ist der Schreibvorgang fertig, übernimmt `write_queued()` alles Gesammelte per `swap` nach `writing_` und schreibt es mit einem einzigen `async_write` über viele Puffer, die direkt auf Köpfe und Nutzlasten zeigen: ein sammelndes Schreiben (Gather-Write) ohne Kopie.
]

#fa(8)[Was geschieht, wenn ein Schreibvorgang nicht startet, und warum darf `write_queued()` die Ausnahme nicht weitergeben?][
Startet ein Schreibvorgang nicht, weil die Puffer keinen Speicher bekommen oder ein Strom den Handler übernimmt und trotzdem wirft, fängt `write_queued()` die Ausnahme, leert `writing_` und schließt die Verbindung über `fail()` mit dem Fehlercode der Ausnahme; die Leseschleife meldet ihn den wartenden Aufrufen. Jede andere Ausnahme eines Stroms verwandelt schon `any_stream` in den Fehler, mit dem der Schreibvorgang endet. Weitergeben darf `write_queued()` nichts, denn es läuft in dem, der sendet, oft in der Coroutine, die einen Aufruf bedient, und deren Abschluss-Handler verwirft Ausnahmen. Bis nach 0.4.0 blieb `writing_` dann gefüllt; `send()` hielt die Verbindung für beschäftigt, und sie schrieb nie wieder (F43).
]

#fa(9)[Was unterscheidet `close()` von `close_when_written()`, und wer braucht das zweite?][
`close()` schließt den Strom sofort; ein laufender Schreibvorgang scheitert, und die Queue verfällt. `close_when_written()` verwirft nur neue Nachrichten und schließt, sobald alles Eingereihte geschrieben ist. Die auslaufende Sitzung beim sanften Stoppen eines Servers braucht das, damit ihre letzten Ablehnungen mit `shutting_down` die andere Seite noch erreichen.
]

#fa(10)[Warum hält `any_stream` einen TCP-Socket direkt und jeden anderen Strom hinter einer virtuellen Schnittstelle?][
Die virtuelle Schnittstelle erlaubt es, Verbindung und Sitzung einmal in der Bibliothek zu übersetzen, statt sie als Templates in jedem Programm für jeden Stromtyp neu zu erzeugen. Sie kostet je Lesen und Schreiben einen indirekten Aufruf und einen typgelöschten Completion Handler, etwa fünf Prozent Durchsatz bei kleinen Aufrufen. TCP ist der häufige Fall und zahlt diesen Preis dank der Abkürzung nicht.
]

#fa(11)[Warum fängt `any_stream` Ausnahmen beim Starten einer Operation, statt sie der Leseschleife zu überlassen, und woran erkennt es, ob es die Operation noch abschließen kann?][
Bei `co_await` startet Asio die Operation erst, wenn die Coroutine angehalten ist, in `awaitable_frame_base::resume()` und außerhalb ihres Rumpfs. Kein `catch` der Leseschleife sieht eine Ausnahme von dort; sie verließe `run()` des `io_context`, und die Leseschleife würde nie fortgesetzt (F42). `any_stream` gibt dem Strom deshalb einen `watched_handler`, dessen erster Move ein Flag setzt. Wirft der Strom, bevor er den Handler übernommen hat, ist der Handler noch da, und `complete_with` schließt die Operation über den Immediate Executor des Handlers mit dem Code ab, den `error_code_for` liefert. Hat er ihn übernommen, kann nur er ihn abschließen, und `start` wirft weiter. Auf dem typgelöschten Weg erkennt `model` dasselbe daran, dass der `any_completion_handler` leer ist.
]

#fa(12)[Warum braucht die In-Memory-Pipe einen Dienst ihres Execution Context, ein Socket aber nicht?][
Die wartenden Operationen eines Sockets gehören dem `io_context`, der sie beim Zerstören mitnimmt. Eine Pipe hält ihre wartenden Operationen selbst, und eine wartende Leseoperation besitzt über ihren Handler die Coroutine, die Sitzung, die Verbindung und damit die Pipe. Diesen Kreis bricht nichts auf. Der `pipe_service` sammelt beim Herunterfahren des Kontexts alle Pipes ein und zerstört ihre wartenden Operationen, ohne die Handler aufzurufen, wie Asio es mit seinen eigenen Operationen tut.
]
