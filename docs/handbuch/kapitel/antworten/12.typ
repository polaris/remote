#import "../../../vorlage.typ": *

== Zu Kapitel 12: Lebensdauer und Speicher <antworten-12>

#fa(1)[Warum nehmen die Coroutinen `std::shared_ptr<…> self` per Wert, und warum darf ein asynchroner Handler trotzdem `remote::context &` per Referenz nehmen?][
Eine Coroutine kopiert ihre Parameter in den Frame. Bei `this` oder einer Referenz wird nur der Verweis kopiert, nicht das Objekt. Die Kopie von `self` im Frame hält Sitzung, `client_impl` oder `server_impl` am Leben, solange die Coroutine läuft. Der Kontext dagegen ist ein Mitglied des `incoming_call`, und den hält `serve_request`, bis der Handler zurückgekehrt oder sein Awaitable fertig ist; so lange gilt die Referenz (Test „the context stays valid while an asynchronous handler waits“). Einen `peer` aus dem Kontext darf der Handler behalten (@kap-lebensdauer-coroutinen).
]

#fa(2)[Was passiert Schritt für Schritt, wenn ein `client` zerstört wird, während ein Aufruf wartet?][
`~client` ruft `close()` auf und kehrt zurück, ohne zu blockieren; `close()` geht per `dispatch` mit `shared_from_this()` auf den Strand. Dort endet das Wiederverbinden, wartende Wiederholungen werden abgebrochen, und die Sitzung schließt. Das Lesen endet mit `operation_aborted`, `fail_pending_calls` weckt den Aufruf, und `run` endet und gibt `self` ab. Der Aufruf gibt Sitzung und Zustand frei und ruft seinen Handler mit `operation_aborted`. Mit dem letzten `shared_ptr` sterben Sitzung, Verbindung und `client_impl` (@abb-zerstoeren). Voraussetzung ist, dass der `io_context` weiterläuft.
]

#fa(3)[Warum ist der rohe Zeiger auf `pending_call` in `calls_` sicher, auch wenn der `io_context` zerstört wird, während der Aufruf wartet?][
Der `pending_call` ist ein Mitglied des `call_state`, der sich nie bewegt; die Adresse gilt, solange der Zustand lebt. Auf jedem gewöhnlichen Weg trägt sich der Aufruf aus, bevor der Zustand stirbt: in `on_response`, mit `abandon_call` in `end_wait` oder in `fail_pending_calls`. Zerstört der `io_context` den wartenden Schritt, ruft `~call_state` `end_call` auf. Das darf er, weil niemand mehr den Strand betreibt, und die Sitzung lebt noch, weil der Zustand sie über `session_` hält. `end_call` setzt den Zeiger nur auf `nullptr`, statt den Eintrag zu löschen: Die Nachrichten-ID bleibt bis zur späten Antwort reserviert, und nichts muss Speicher anfordern (Abschnitt „Aufrufe, die die Sitzung per Adresse kennt“).
]

#fa(4)[Warum wandert der Platz eines eingehenden Aufrufs in seine Antwort, und welche zwei Lebensdauern trennt das?][
Ein Aufruf soll seinen Platz unter den `max_in_flight` behalten, bis seine Antwort geschrieben ist; sonst puffert ein Gegenüber, das nicht liest, beliebig viele Antworten. Der Platz ist ein `shared_ptr<void>`, dessen Löscher den Zähler senkt, und die Antwort trägt ihn als `keep_alive`. So wird der Speicher der Anfrage, also Zone, Argumente und Frame, frei, sobald der Handler fertig ist, der Platz aber erst, wenn die Antwort geschrieben, verworfen oder mit der Verbindung zerstört ist (@abb-lebensdauer-platz).
]

#fa(5)[Warum halten Peer und Stream ihre Sitzung nur als `weak_ptr`, und welcher Zyklus entstünde sonst bei einem Stream?][
Ein Peer, den ein Handler aufbewahrt, hielte sonst die Verbindung offen; so scheitern seine Aufrufe nach dem Schließen mit `not_connected`. Bei einem Stream hält die Sitzung den eingetragenen Stream über `outgoing_call::owner`, und ein Client hält seine Sitzung. Hielte der Stream über das Ziel seiner Anfrage den Client, wäre der Ring Stream → Client → Sitzung → Stream geschlossen. `stream_state::begin` nimmt das Ziel deshalb mit `std::exchange` heraus und merkt sich nur einen `weak_ptr` auf die Sitzung; der Stream überlebt so seinen Client (Abschnitt „Rückverweise als `weak_ptr`“).
]

#fa(6)[Mit welchem Allocator legt ein Aufruf seinen Zustand an, und warum gibt `finish` ihn frei, bevor der Handler läuft?][
Mit dem Allocator, der seinem Completion Handler zugeordnet ist, und ohne einen solchen mit Asios `recycling_allocator`; auch das Warten auf dem Strand nutzt ihn. Asios Regel für zusammengesetzte Operationen verlangt, dass dieser Speicher frei ist, bevor der Handler läuft, damit der Handler ihn sofort für die nächste Operation wiederverwenden kann. `finish` nimmt deshalb Fehler und Antwort aus dem Zustand, gibt ihn frei, wandelt um und ruft erst dann den Handler (@kap-lebensdauer-allocator).
]

#fa(7)[Welcher Ring hielt eine Pipe und ihre Sitzung am Leben, warum fand ihn nur der Build unter Linux, und wie bricht ihn der `pipe_service`?][
Der `pipe_state` hielt die wartende Leseoperation, deren Handler die Coroutine `session::run` fortsetzt. Deren Frame hält die Sitzung, die Sitzung die Verbindung, die Verbindung den `pipe_stream` und der wieder den `pipe_state`. Weil die Operation in der Pipe lag und nicht im `io_context`, zerstörte dieser beim Herunterfahren nichts davon. LeakSanitizer meldete das Leck unter Linux; Apple clang hat keinen LeakSanitizer. Seit 594f396 meldet sich jeder `pipe_state` beim `pipe_service` seines Execution Context an. Dessen `shutdown()` gibt alle Pipes auf, und `abandon()` zerstört ihre wartenden Operationen, ohne sie aufzurufen (@abb-pipe-zyklus).
]

#fa(8)[Welche Teile des Speichers einer Verbindung sind seit 0.4.0 begrenzt, und welche nicht?][
Seit 0.4.0 begrenzt sind die eingehenden Aufrufe und ihre Antworten in der Schreib-Queue, je höchstens `max_in_flight`, und die Elemente eines Streams: `stream_window` beim Leser, der Kredit beim Schreiber. Schon vorher begrenzt waren Größe und Elemente einer Nachricht. Nach 0.4.0 kamen die Ablehnungen mit `overloaded` oder `shutting_down` dazu, die eine Seite schreibt, während sie auf eigene Antworten oder Kredit wartet: höchstens `max_queued_refusals` ungeschrieben, je rund 130 Bytes statt der 16 KiB aus zwei `sbuffer` mit je 8 KiB in 0.4.0. Ebenso kam beim Schreiber eines Streams das eigene Fenster für ungeschriebene Elemente dazu, gleich wie viel Kredit der Leser gewährt (F41). Nicht begrenzt sind die eigenen Aufrufe und Benachrichtigungen, die der Nutzer startet (@tab-speicher).
]
