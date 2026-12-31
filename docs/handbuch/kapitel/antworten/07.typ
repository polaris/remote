#import "../../../vorlage.typ": *

== Zu Kapitel 7: Client <antworten-7>

#fa(1)[Welche Aufgaben hat der Client in 0.4.0 an die Sitzung abgegeben, und welche sind ihm geblieben?][
Abgegeben hat er alles, was eine Verbindung mit ihren Aufrufen tut: die Leseschleife, das Vergeben der Nachrichten-IDs, wobei belegte übersprungen werden, das Eintragen wartender Aufrufe mit ihrer Frist, das Zuordnen der Antworten, das Aufgeben mit `remote.cancel` und das Scheitern der wartenden Aufrufe, wenn die Verbindung endet. Das ist derselbe Code wie beim Server. Geblieben sind ihm die Verbindungen (`connect`, `open`, `attach`, `replace_session`, das Wiederverbinden), der Aufruf als Operation mit `call_op`, `call_state` und den Schritten aus `strand_op.h`, das Wiederholen mit `retry_policy` sowie `notify`, `close` und das blockierende `call`.
]

#fa(2)[Warum ist `async_call` eine mit `async_compose` zusammengesetzte Operation und keine Coroutine mehr?][
Damit sich ein Aufruf wie eine Operation von Asio verhält: Er endet auf dem zugeordneten Executor seines Completion Handlers, holt seinen Zustand vom zugeordneten Allocator und gibt ihn vor dem Aufruf des Handlers zurück, hält den Executor des Handlers beschäftigt, endet nie innerhalb von `async_call` und lässt nur die Abbrucharten zu, die er einhalten kann, den terminalen und den partiellen. Eine mit `co_spawn` gestartete Coroutine legt ihren Rahmen mit eigenem Speicher an und bestimmt die Abbrucharten selbst. Der Preis sind die Schritte in `strand_op.h`.
]

#fa(3)[Wo läuft die Operation `self` beim Start und wo zum Abschluss, warum nie auf dem Strand, und wie kommt sie trotzdem auf den Strand und zurück?][
`async_compose` ruft `call_op` auf dem Thread des Aufrufers auf, sobald das Token den Aufruf anstößt, bei einem Callback noch in `async_call`, mit `co_await` beim Warten: Das ist `start`. `finish` läuft auf dem Executor des Handlers; bei `co_await` ist das derselbe Thread. Auf dem Strand läuft `self` nie, weil jede Ausführung einer solchen Operation ihren Cancellation Slot leert, über den gleichzeitig auf dem Executor des Handlers ein Abbruch kommen kann. Zwei Threads griffen sonst ungeschützt auf den Slot zu. Auf den Strand kommt die Operation getragen: `strand_step` ist ein Completion Handler, dessen zugeordneter Executor der Strand ist und dessen Allocator der des Handlers; er hält `self`. `start_on_strand` gibt `begin_step` mit `dispatch` an den Strand, und `return_step` gibt `self` mit `dispatch` an den Executor des Handlers zurück.
]

#fa(4)[Wozu zählt der Zustand die weitergeleiteten Abbrüche, und was tut `finish`, wenn einer noch nicht gelaufen ist?][
Der Weiterleiter stellt `cancel()` mit einem rohen Zeiger auf den Zustand in den Strand. Gäbe `finish` den Zustand frei, bevor dieser Abbruch gelaufen ist, griffe er auf freigegebenen Speicher zu. Deshalb zählt `cancels_posted_` auf dem Executor des Handlers die weitergeleiteten Abbrüche und `cancels_done_` auf dem Strand die gelaufenen, als `std::atomic` mit release und acquire. Fehlt noch einer, stellt `return_after_cancellations` einen weiteren `return_step` per `post` in den Strand. Weil der Strand der Reihe nach ausführt, sind alle Abbrüche gelaufen, wenn er dran ist. Neue kommen nicht hinzu, denn der erste Lauf von `finish` hat den Slot schon geleert.
]

#fa(5)[Warum hält `return_step` Arbeit auf dem Executor des Handlers, obwohl der Zustand das schon tut?][
Weil `finish` den Zustand und mit ihm dessen Arbeit freigeben kann, bevor `dispatch` auf dem Thread des Strands zurückgekehrt ist. Hat der andere `io_context` dann nichts mehr zu tun, kehrt sein `run()` zurück, und der Nutzer zerstört ihn, während der Thread des Strands noch in `dispatch` steckt und dessen Bedingungsvariable benachrichtigt. ThreadSanitizer fand diesen Wettlauf unter Linux (Fix 237cb58). `return_step` hält deshalb eigene Arbeit, bis `dispatch` zurück ist („calls keep the executor of their completion handler busy until they have left it“).
]

#fa(6)[Wie unterscheidet `end_wait` eine Antwort, eine abgelaufene Frist, einen Abbruch und das Ende der Wartezeit vor einem erneuten Senden?][
Zuerst an `retrying_`: Dann war es die Wartezeit, und der nächste Versuch wird gesendet, außer der Aufruf wurde inzwischen abgebrochen, dann scheitert er mit `operation_aborted`. Sonst entscheidet `call_.done`. Ist es gesetzt, kam die Antwort oder endete die Verbindung; ein Fehler darin geht an `retry()`. Ist es nicht gesetzt, lief die Frist ab (das Warten endete mit Erfolg) oder der Aufruf wurde abgebrochen (`operation_aborted` oder `cancelled_`). In beiden Fällen trägt `abandon_call` den Aufruf aus und sendet `remote.cancel`; er scheitert mit `timed_out` oder `operation_aborted`, und `retry()` entscheidet, wobei ein abgebrochener Aufruf nie erneut gesendet wird. Weil `done` vor dem Ergebnis des Wartens zählt, gewinnt eine Antwort, die vor dem Aufwachen eingetragen wurde, auch wenn die Frist gleichzeitig ablief (@tab-timer).
]

#fa(7)[Unter welchen Bedingungen sendet der Client einen Aufruf erneut, und warum nicht nach jeder Zeitüberschreitung?][
Der Aufruf ist nicht abgebrochen, geht über den Client und nicht über einen Peer, hat noch Versuche übrig (`max_attempts`, voreingestellt 1), sein Fehler ist `retryable`, und entweder hat die Gegenseite ihn nicht ausgeführt (`not_executed`) oder die Prozedur ist `idempotent`. Außerdem darf `close()` nicht gelaufen sein, seit er begann. Dann wartet er `wait_after(n)` und sendet erneut. `timed_out` ist zwar `retryable`, aber nicht `not_executed`: Nur die Antwort kam zu spät, die Gegenseite hat den Aufruf womöglich ausgeführt, und auch `remote.cancel` erreicht sie vielleicht zu spät. Zweimal laufen darf nur eine idempotente Prozedur.
]

#fa(8)[Wozu braucht das Wiederverbinden einen Generationszähler und ein Abbruchsignal?][
Das Signal ist an den Cancellation Slot der Coroutine gebunden und beendet Warten und Verbinden sofort, erreicht sie aber nur, solange sie in einer Operation wartet. Den Zähler `generation_` erhöht jedes `stop_reconnecting`. Wer eine Entscheidung trifft, vergleicht ihn mit dem Stand, den er kannte: der Completion Handler von `session::run`, bevor er das Wiederverbinden startet, und die Coroutine nach dem Warten, nach einer neuen Verbindung und nach einem Fehlschlag. So bemerkt auch eine Coroutine, die gerade eine Verbindung bekam, oder ein Handler, der erst starten will, dass `close`, `attach` oder `async_connect` dazwischenkam.
]
