#import "../../../vorlage.typ": *

== Zu Kapitel 11: Nebenläufigkeit <antworten-11>

#fa(1)[Wie viele Threads legt `remote` an, und auf welchen Executoren laufen der Code einer Verbindung, ein Aufruf und ein synchroner Handler mit eigenem Executor?][
Keinen. Wie viele Threads den `io_context` betreiben und ob es einen Thread-Pool gibt, entscheidet der Nutzer. Was zu einer Verbindung gehört, Sitzung, Verbindung und die Handler ohne eigenen Executor, läuft auf ihrem Strand. Ein Aufruf beginnt beim Anstoßen auf dem Thread des Aufrufers, wechselt mit `dispatch` auf den Strand und endet auf dem Executor seines Completion Handlers. Ein synchroner Handler mit eigenem Executor läuft dort, etwa auf einem Thread-Pool; Umwandeln der Argumente und Antworten bleiben auf dem Strand (@abb-strand-karte, @abb-pool).
]

#fa(2)[Welcher Zustand ist durch einen Strand geschützt, welcher durch einen Mutex, welcher durch ein Atomic, und welcher braucht gar keinen Schutz?][
Strand: Sitzung, Verbindung, die Strand-Felder von `call_state`, `next_state` und `stream_state`, der Zustand von `client_impl`, Acceptor und `sessions_ended_` des Servers. Mutex: die wachsende Handler-Tabelle des Clients (`handlers_mutex_`), `sessions_` und `stopped_` des Servers und der `pipe_state` einer In-Memory-Pipe. Atomic: `cancels_done_`, `incoming_call::cancelled` und `started_` des Servers. Ohne Schutz: die eingefrorene, unveränderliche Handler-Tabelle, `cancels_posted_`, das nur ein Executor berührt, und der `thread_local` Zufallsgenerator. Zustand in Handlern schützt der Nutzer (@tab-zugriff).
]

#fa(3)[Warum braucht die Handler-Tabelle nach dem Start keinen Lock, und warum setzt der Server `started_` erst zum Schluss?][
Nach dem Start wird sie nie mehr geschrieben, und gleichzeitiges Lesen ist kein Wettlauf. Es muss nur jeder Leser die fertige Tabelle sehen. Die Annahmeschleife bekommt sie über `co_spawn`, und diese Übergabe synchronisiert. `serve()` auf einem anderen Thread prüft `started_`: Wer das Atomic als `true` liest, sieht alles, was vor dem Schreiben geschah, also die eingebauten Prozeduren und den fertigen `shared_ptr<const handler_table>`. Würde `started_` früher gesetzt, könnte ein solcher Thread eine halb fertige Tabelle sehen. Der Client friert seine Tabelle mit `freeze_handlers()` unter `handlers_mutex_` ein, bevor er an den Strand übergibt (Abschnitt „Warum die Handler-Tabelle keinen Lock braucht“).
]

#fa(4)[Warum betritt `async_call` den Strand mit `dispatch`, und was garantiert das einem Handler, der die Gegenseite aufruft und danach eine Benachrichtigung schickt?][
Läuft der Aufrufer schon auf dem Strand, führt `dispatch` `begin_step` sofort aus, noch innerhalb von `async_call`, und die Anfrage liegt in der Schreib-Queue, bevor der Handler weitersendet. Ein Handler, der über seinen Peer aufruft und danach benachrichtigt, schickt also erst die Anfrage und dann die Benachrichtigung (Test „a call that a handler makes goes out before what the handler sends after it“). Mit `post` stünde die Anfrage hinter allem, was der Handler bis zu seinem nächsten `co_await` sendet. Allgemein geht, was ein Thread nacheinander an eine Verbindung schickt, in dieser Reihenfolge hinaus (Abschnitt „`dispatch`, `post` und die Reihenfolge“).
]

#fa(5)[Wie kommt ein Abbruch vom Executor des Handlers auf den Strand, und warum zählt der Zustand die weitergeleiteten Abbrüche?][
Der `cancellation_forwarder` im Cancellation Slot stellt den Abbruch per `post` auf den Strand und zählt ihn in `cancels_posted_`. Auf dem Strand ruft er `cancel()` des Zustands auf, das zuletzt `cancels_done_` mit release erhöht. Der Zustand muss frei sein, bevor der Handler läuft, darf aber nicht verschwinden, solange ein weitergeleiteter Abbruch noch auf ihn zeigt. Deshalb vergleicht `return_after_cancellations` zu Beginn von `finish` die beiden Zähler. Steht ein Abbruch aus, geht die Operation per `post` noch einmal über den Strand, hinter den Abbruch, und gibt den Zustand erst danach frei (@abb-abbruch-kreuzt). So hat der Zustand genau einen Besitzer, ohne `shared_ptr`.
]

#fa(6)[Warum dürfen `fail_pending_calls` und `cancel_incoming_calls` über ihre Tabellen laufen, obwohl die Geweckten weiterlaufen und sich austragen? Welche zwei Techniken stecken dahinter?][
Erstens *erst herausnehmen*: `fail_pending_calls` verschiebt `calls_` in eine lokale Tabelle und läuft über diese. Wer später `calls_` berührt, findet eine leere Tabelle, und alle Nachrichten-IDs sind sofort frei. Zweitens *die Fortsetzung wird eingereiht*: `cancel_incoming_calls` läuft direkt über `incoming_`. `cancel()` setzt die Coroutine nicht sofort fort, weil Asio einen Completion Handler nie in der auslösenden Funktion aufruft und alles auf demselben Strand läuft. Die Einträge löscht erst der `scope_exit` in `serve_request`, wenn Schleife und `run()` fertig sind (@abb-fail, @kap-nebenlaeufigkeit-fail).
]

#fa(7)[Was muss ein synchroner Handler leisten, der auf einem Thread-Pool läuft?][
Er muss threadsicher sein, denn er kann gleichzeitig mit sich selbst laufen, auch für zwei Aufrufe derselben Verbindung. Er lässt sich nicht unterbrechen, kann aber `context::cancelled()` abfragen. Der Pool muss länger leben als der Server und kürzer als der `io_context`, weil das Ergebnis auf den Strand zurückgeht. Ein Generator darf nichts Threadgebundenes, etwa einen gesperrten `std::mutex`, über ein `co_yield` halten, weil jeder Schritt auf einem anderen Thread laufen kann (Abschnitt „Synchrone Handler auf einem Thread-Pool“, @kap-server-executor).
]

#fa(8)[Welchen Wettlauf fand ThreadSanitizer in 237cb58, und wie beseitigt ihn `return_step`?][
Ein Aufruf kehrte mit `dispatch` zum Executor seines Handlers zurück, im Test dem eines zweiten `io_context`. `dispatch()` reihte die Operation ein und weckte danach dessen Bedingungsvariable. Dazwischen konnte der andere Thread die Operation ausführen, den Zustand mit seinem Arbeitsschutz freigeben, den Handler aufrufen und mangels Arbeit aus `run_for()` zurückkehren. Der Test zerstörte den `io_context`, während der erste Thread noch in `dispatch()` steckte. `return_step` hält jetzt mit `make_work_guard` Arbeit auf dem Executor des Handlers, bis `dispatch()` zurückgekehrt ist (@abb-rueckkehr). Ein `pausing_executor` macht den Fund in einem zweiten Test reproduzierbar.
]
