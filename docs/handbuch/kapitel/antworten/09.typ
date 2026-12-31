#import "../../../vorlage.typ": *

== Zu Kapitel 9: Kontext und Peer <antworten-9>

#fa(1)[Worin unterscheiden sich Client und Server seit 0.4.0 noch, und worin nicht mehr?][
Nur noch darin, wie ihre Verbindungen entstehen: Der Client baut sie auf und kann sie mit `options::reconnect` neu aufbauen, der Server nimmt sie an. Danach bedient auf beiden Seiten dieselbe `session` die Verbindung, beide bieten Prozeduren über eine Handler-Tabelle an, und beide rufen die Gegenseite auf, der Client über `client`, ein Handler auf beiden Seiten über `ctx.peer()`. Beide beantworten Aufrufe unbekannter Prozeduren mit `unknown_procedure` (@kap-peer-enden).
]

#fa(2)[Woran erkennt `remote`, ob ein Handler den Kontext bekommt, und was kostet das zur Laufzeit?][
An der Signatur des Handlers: `handler_for` lässt einen Handler zu, der mit den Argumenten oder mit `remote::context &` und den Argumenten aufrufbar ist, und `call_handler` wählt mit `if constexpr` die Form ohne Kontext, wenn sie geht. Zur Laufzeit gibt es keinen Zweig. Den Kontext legt die Sitzung für jeden Aufruf an, aber er ist nur ein Zeiger auf den `incoming_call` (@kap-peer-kontext).
]

#fa(3)[Wie lange ist ein Kontext gültig, und warum darf ein asynchroner Handler ihn als Referenzparameter nehmen?][
Bis der Handler zurückkehrt oder, wenn er ein Awaitable liefert, bis dieses fertig ist. Der Kontext ist ein Mitglied von `incoming_call`, und den hält die Coroutine, die den Aufruf bedient, als `shared_ptr` in ihrem Frame, bis die Antwort gepackt ist. Deshalb lebt der Kontext länger als jedes Awaitable des Handlers, und eine Referenz darauf hängt nicht. Wer die Gegenseite später noch braucht, bewahrt den Peer auf, nicht den Kontext.
]

#fa(4)[Was passiert bei einem Abbruch mit einem asynchronen Handler, und was mit einem synchronen auf einem Thread-Pool?][
In beiden Fällen setzt `incoming_call::cancel()` das atomare Flag hinter `context::cancelled()`. Beim asynchronen Handler sendet es außerdem einen terminalen Abbruch an den Cancellation Slot seiner Coroutine: Die Operation, auf die er wartet, scheitert mit `operation_aborted`, ebenso die nächste. Ein synchroner Handler lässt sich nicht unterbrechen; der Slot wird ihm nicht weitergereicht, weil er auf dem Strand ausgelöst würde, während der Handler anderswo läuft. Er fragt `ctx.cancelled()` ab und hört von sich aus auf. Benachrichtigungen werden nie abgebrochen.
]

#fa(5)[Warum hält ein Peer seine Sitzung nur über einen `weak_ptr`? Welcher Zyklus entstünde sonst?][
Weil Handler Peers über ihren Aufruf hinaus aufbewahren, die Verbindung aber trotzdem enden und freigegeben werden soll. Mit einem `shared_ptr` hielte jeder aufbewahrte Peer Sitzung, Verbindung und Puffer fest. Schlimmer: Die Sitzung besitzt die Handler-Tabelle, die Tabelle den Handler, ein Handler vielleicht seine Abonnentenliste und die Liste den Peer. Hielte der Peer die Sitzung, besäße die Sitzung sich selbst (@abb-peer-besitz). Mit dem `weak_ptr` sperrt ein Aufruf die Sitzung auf dem Strand und scheitert mit `not_connected`, wenn sie fort ist.
]

#fa(6)[Warum wird ein Aufruf über einen Peer nie wiederholt, auch wenn die Prozedur idempotent ist?][
Ein Peer gehört zu genau einer Sitzung, und eine Sitzung kommt nicht wieder, wenn ihre Verbindung scheitert. Nach einem Wiederverbinden gibt es eine neue Sitzung mit neuen Peers. Ein zweiter Versuch hätte also kein Ziel. `peer::async_call` setzt `idempotent = false`, `retry_policy_of` gibt für einen Peer einen einzigen Versuch zurück, und `call_state::retry` bricht ab, wenn das Ziel kein Client ist.
]

#fa(7)[Warum stören sich die Nachrichten-IDs der beiden Richtungen nicht?][
Weil jede Sitzung die IDs ihrer eigenen Anfragen vergibt und Antworten und Anfragen in verschiedenen Tabellen nachschlägt. Eine Antwort trägt die ID einer Anfrage dieser Seite und wird in `calls_` gesucht. Eine Anfrage trägt eine ID der Gegenseite und landet in `incoming_`. Zwei Anfragen in entgegengesetzten Richtungen dürfen deshalb dieselbe ID haben.
]

#fa(8)[Welche zwei Verklemmungen drohen bei Rückrufen, und wie verhindert `remote` die eine und der Nutzer die andere?][
Erstens ein blockierter Strand: Ein Handler, der blockierend auf das Ergebnis seines Rückrufs wartet, hält den Strand, auf dem die Antwort ankommen müsste. Das verhindert der Nutzer, indem er mit `co_await` wartet. Zweitens der Gegendruck: Pausierte der Leser am Limit `max_in_flight`, auch während Handler auf Rückrufe warten, bliebe die Antwort ungelesen, die Handler würden nie fertig und ihre Plätze nie frei. Das verhindert `remote`: `must_pause_reading()` pausiert nur, solange `waiting_calls_ == 0`. Aufrufe über das Limit hinaus lehnt die Sitzung dann mit `overloaded` ab (@abb-peer-verklemmung).
]
