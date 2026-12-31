#import "../../../vorlage.typ": *

== Zu Kapitel 8: Server <antworten-8>

#fa(1)[Warum braucht der Server einen Mutex, und welche Stellen berühren `sessions_`?][
Fünf Stellen auf verschiedenen Executoren: die Annahmeschleife auf dem Strand des Servers und `serve()` auf beliebigem Thread, beide über `add_session`; der Completion Handler jeder Sitzung auf deren Strand, der sie austrägt; `stop()` auf beliebigem Thread; `async_stop` auf dem Strand des Servers. Kein einzelner Strand deckt das ab. `stopped_` liegt unter demselben Mutex, weil `add_session` es zusammen mit dem Eintragen prüft. Der Lock ist kurz und liegt nicht im Weg eines Aufrufs.
]

#fa(2)[Was ändert sich dadurch, dass die Handler-Tabelle `unique_function` statt `std::function` speichert, und wann legt `unique_function` Speicher an?][
Ein Handler muss nicht mehr kopierbar sein, also braucht er keinen `std::shared_ptr` mehr: eine Allokation und eine Indirektion weniger je Handler. Die Tabelle lässt sich nicht mehr kopieren, aber das braucht niemand; sie wird beim Start in einen `std::shared_ptr<const handler_table>` verschoben. Speicher legt `unique_function` nur an, wenn das Funktionsobjekt größer als drei Zeiger ist, stärker ausgerichtet als `std::max_align_t` oder sich nicht ohne Ausnahme verschieben lässt. Ein Eintrag für ein Lambda ohne Captures oder einen Funktionszeiger liegt im Puffer, einer von `make_handler_on` wegen des Executors immer auf dem Heap.
]

#fa(3)[Warum wandelt `make_handler` die Argumente sofort um und nicht erst in der Coroutine, und wie entscheidet `call_handler`, ob ein Handler den Kontext bekommt?][
Damit ein Fehler beim Umwandeln als `invalid_arguments` gemeldet wird, bevor der Handler läuft, und bei einem Handler mit Executor auf dem Strand, ohne Umweg über den Executor. Die Coroutine bekommt dann nur noch Werte: das Tupel per Wert und Zeiger auf Handler und Kontext. Die Länge prüft `convert_arguments` selbst, denn msgpack täte es nicht. `call_handler` entscheidet mit `if constexpr`: Lässt sich der Handler ohne Kontext aufrufen, bekommt er keinen, sonst den Kontext als erstes Argument. Die Wahl fällt beim Übersetzen.
]

#fa(4)[Warum ist der reservierte Präfix „remote.“ ein Constraint und kein `static_assert`, und wozu gibt es ihn?][
Namen mit „remote.“ gehören der Bibliothek: `remote.cancel`, `remote.credit` und `remote.item` behandelt die Sitzung als Benachrichtigungen selbst, und `remote.procedures` bedient jede Seite. Eine Prozedur `remote.cancel` wäre nie als Benachrichtigung bei ihrem Handler angekommen. Ein Constraint lässt die Überladung von `add_procedure` für solche Namen verschwinden, und ein Concept mit einem `requires`-Ausdruck kann das abfragen; so prüfen die Tests es mit `static_assert`. Ein fehlschlagendes `static_assert` im Rumpf bräche das Übersetzen ab. Weil der Name ein Template-Argument ist, lässt sich `reserved_name` beim Übersetzen auswerten.
]

#fa(5)[Wie kommt `remote.procedures` in die Handler-Tabelle, und warum braucht die Sitzung dafür keinen Sonderfall?][
`add_builtin_handlers` läuft, wenn eine Seite ihre Prozeduren beisammen hat, beim Server in `start()`, beim Client in `freeze_handlers()`. Es sammelt die Namen, nimmt den eigenen dazu, sortiert sie und trägt mit `try_emplace` einen Eintrag von `make_handler` ein, der eine Kopie der Liste zurückgibt. Die Liste genügt einmal, weil sich die Tabelle danach nicht mehr ändert. Für die Sitzung ist das ein Eintrag wie jeder andere: suchen, aufrufen, warten, antworten.
]

#fa(6)[Welchen Wettlauf schließt die Prüfung von `stopped_` in `add_session`, und warum hält der Completion Handler von `run` die Sitzung?][
Kommt eine Verbindung an oder ruft jemand `serve()`, während `stop()` oder `async_stop` läuft, würde die Sitzung sonst eingetragen, nachdem alle Sitzungen geschlossen oder zum Auslaufen gebracht wurden, und bliebe offen. Unter dem Mutex sieht `add_session` `stopped_` und schließt sie sofort. Die Sitzung hält der Handler, damit ihre Adresse, der Schlüssel in `sessions_`, nicht an eine neue Sitzung geht, bevor sie ausgetragen ist. Sonst fände `emplace` den Schlüssel noch vor und trüge die neue nicht ein, und das `erase` der alten nähme ihn heraus: Die neue Sitzung stünde nirgends, und `stop()` erreichte sie nicht.
]

#fa(7)[Wie läuft ein Handler, der mit einem Executor registriert ist, und warum bekommt er den Cancellation Slot des Aufrufs nicht?][
Die Sitzung ruft den Eintrag auf dem Strand; dort werden die Argumente umgewandelt. `invoke_on` startet `invoke` mit `co_spawn` auf dem Executor, wo der Handler läuft und sein Ergebnis gepackt wird. Danach setzt `invoke_on` auf dem Strand fort, mit dem Ergebnis oder der Ausnahme, und die Sitzung antwortet von dort. Den Slot bekommt der Handler nicht, weil er sich als synchroner Handler ohnehin nicht unterbrechen lässt und der Slot auf dem Strand ausgelöst würde, während er anderswo läuft; Slots sind nicht threadsicher. Er fragt stattdessen `context::cancelled()` ab, ein atomares Flag des Aufrufs.
]

#fa(8)[Wie läuft `async_stop` ab, und warum kann es das Ende der letzten Sitzung nicht verpassen?][
`async_stop` startet `stop_gracefully` mit `co_spawn` auf dem Strand des Servers. Die Coroutine schaltet `throw_if_cancelled` ab, schließt den Acceptor, setzt unter dem Mutex `stopped_` und ruft `drain()` jeder Sitzung auf deren Strand. Dann prüft sie in einer Schleife: abgebrochen, dann `stop()` und `operation_aborted`; keine Sitzung mehr, dann fertig; sonst warten auf `sessions_ended_`. Der Completion Handler der Sitzung, die als letzte nach dem Stopp endet, stellt `sessions_ended_.cancel()` in denselben Strand. Prüfen und Beginn des Wartens geschehen dort in einem Schritt: Kommt `cancel()` vorher, ist die Tabelle schon leer; kommt es danach, weckt es das Warten.
]
