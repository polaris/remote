#import "../../../vorlage.typ": *

== Zu Kapitel 3: Architektur <antworten-3>

#fa(1)[Welche Schichten hat `remote`, und an welchen Stellen ist die Schichtung nicht streng?][
Unter dem Nutzercode liegen die typisierte API (`procedure`, `invocation`, `stream<T>`, `generator<T>`, `context`), die Endpunkte (`client`, `server`, `peer`), die Operationen (`call_op` mit `call_state`, `next_op` mit `stream_state`, die Schritte aus `strand_op.h`), die Sitzung mit der Handler-Tabelle, Transport und Protokoll (`connection`, `any_stream`, `protocol`) und als Grundlage Asio, msgpack-cxx und `error.h` (@abb-schichten). Nicht streng ist die Schichtung an drei Stellen: Operationen kennen den Client, denn ihr Ziel ist ein `shared_ptr<client_impl>` oder ein `weak_ptr<session>`, sie fragen vor jedem Versuch nach der aktuellen Sitzung und melden sich zum Wiederholen beim Client an. Die Sitzung kennt die Operationen nur über `pending_call` per Adresse und weckt sie, indem sie dessen Timer abbricht. Und die Griffe der API greifen nach unten durch: `context` auf den `incoming_call`, `peer` auf die Sitzung, `stream<T>` auf seinen `stream_state`.
]

#fa(2)[Warum ist die Sitzung eine eigene Schicht, und was unterscheidet Client und Server dann noch?][
Weil beide Enden einer Verbindung dasselbe tun: Aufrufe schicken und ihre Antworten zuordnen, Aufrufe der anderen Seite annehmen und ihre Handler starten, begrenzen, abbrechen und auslaufen lassen. Eine einzige Klasse dafür macht die Verbindung symmetrisch; jede Seite kann aufrufen und bedienen. Client und Server unterscheiden sich nur darin, wie sie Sitzungen anlegen und beenden: Der Client hat höchstens eine Sitzung auf seinem eigenen Strand, verbindet sich, verbindet sich neu und wiederholt Aufrufe. Der Server nimmt Verbindungen an, gibt jeder einen eigenen Strand und stoppt sie, auf Wunsch sanft (@kap-sitzung).
]

#fa(3)[Wer hält eine Sitzung am Leben, und warum hält der Server seine Sitzungen nur als `weak_ptr`?][
Ihre Coroutinen: Die Leseschleife `run` nimmt die Sitzung als `self`, und ihr Completion Handler hält sie zusätzlich; ebenso `serve_request`, `serve_notification`, `watch_drain` und `await_credit`. Beim Client hält außerdem `client_impl::session_` die aktuelle Sitzung, bis sie ersetzt oder geschlossen wird, und ein Aufruf hält sie, solange ein Versuch wartet. `peer`, `incoming_call`, `stream_state` und der Deleter des Platzes verweisen nur schwach auf sie. Der Server hält seine Sitzungen schwach, weil ihre Lebensdauer an der Verbindung hängen soll, nicht an ihm: Die Tabelle `sessions_` dient nur dazu, sie bei `stop()` und `async_stop()` zu finden. Den Eintrag löscht der Completion Handler der Leseschleife; weil er die Sitzung bis dahin hält, kann keine andere Sitzung ihre Adresse, den Schlüssel der Tabelle, vorher bekommen.
]

#fa(4)[Was passiert mit `client_impl`, wenn der Nutzer den `client` zerstört, während ein Aufruf läuft?][
Der Destruktor ruft `close()` auf und kehrt sofort zurück. `close()` wechselt auf den Strand, beendet das Wiederverbinden und die Wartezeiten vor einer Wiederholung und schließt die Sitzung; laufende Aufrufe enden mit `operation_aborted` (Test „closing the client fails pending calls“). `client_impl` selbst lebt weiter, solange jemand es hält: der laufende Aufruf über sein Ziel `request_.target` und der Completion Handler der Leseschleife. Haben beide geendet, wird `client_impl` zerstört. Deshalb muss der Nutzer seinen `client` nicht so lange leben lassen wie seine Aufrufe.
]

#fa(5)[Warum darf die Sitzung mit rohen Zeigern auf `pending_call` und `incoming_call` verweisen?][
Weil beide Seiten dafür sorgen, dass der Zeiger nie hängt, und weil alle Zugriffe auf dem Strand stattfinden. `call_state` liegt fest im Speicher und trägt seinen `pending_call` bei der Sitzung aus, sobald ein Versuch endet, notfalls in seinem Destruktor, wenn die Operation zerstört wird, während sie wartet. Den `incoming_call` besitzt der Frame von `serve_request`, und ein `scope_exit` trägt ihn aus, bevor der Frame endet. Besäße die Sitzung die Aufrufe, hielte sie Operationen länger am Leben als nötig, und `call_state` müsste statt mit dem Allocator des Completion Handlers als `shared_ptr` angelegt werden.
]

#fa(6)[Warum ist `client` weder kopierbar noch verschiebbar, `peer` aber kopierbar und `stream<T>` verschiebbar?][
Eine Kopie von `client` hätte keine klare Bedeutung, zwei Griffe auf dieselbe Verbindung oder zwei Verbindungen, und ein verschobener Client hätte `impl_ == nullptr`, was jede Methode und der Destruktor prüfen müssten. Wer einen Client herumreichen will, legt ihn in einen `unique_ptr` oder `shared_ptr`. `peer` besitzt nichts, er ist nur ein schwacher Verweis auf eine Verbindung; Kopien meinen dieselbe Verbindung, und `operator==` vergleicht genau das. `stream<T>` hat genau einen Leser, deshalb ist er nicht kopierbar; verschiebbar ist er, weil man Streams aus Funktionen zurückgeben und in Container legen will. Ein verschobener Stream ist leer, und `async_next` darauf wirft `std::logic_error`.
]

#fa(7)[Wo läuft ein Aufruf an, wo wartet er, und auf welchem Executor endet er?][
Er läuft in `async_call` selbst an, auf dem Thread des Aufrufers: Der erste Schritt der mit `async_compose` gebauten Operation legt den Zustand mit dem Allocator des Completion Handlers an und wechselt mit `dispatch` auf den Strand der Verbindung, sofort, wenn der Aufrufer schon dort läuft. Auf dem Strand wird gesendet, gewartet und gegebenenfalls erneut gesendet; Abbrüche kommen auf dem Executor des Handlers an und werden an den Strand weitergereicht. Am Ende kehrt die Operation auf den Executor zurück, der dem Completion Handler zugeordnet ist, ohne eigenen auf den Strand, wandelt das Ergebnis um und ruft den Handler auf. Bei `co_await` ist der Thread des Aufrufers einer, der den Executor des Handlers betreibt; bei einem Callback oder `use_future` kann es jeder Thread sein (@tab-architektur-executoren).
]

#fa(8)[Welche Teile von `remote` müssen in Headern stehen, und warum bindet kein öffentlicher Header `session.h` oder `connection.h` ein?][
In Headern steht alles, was von Typen des Nutzers abhängt: `procedure::operator()` packt Argumente, `call_op<Result>` wandelt das Ergebnis um, `make_handler` verpackt einen Handler und wandelt seine Argumente um, `next_op<T>` wandelt Elemente um, `pack_item` serialisiert sie, und `attach` und `serve` hüllen einen Strom beliebigen Typs in `any_stream` ein. Diese Templates geben typfreie Dinge weiter, Bytes, msgpack-Objekte, einen `procedure_handler` oder einen `any_stream`, und alles dahinter steht in `.cpp`-Dateien. Die öffentlichen Header halten nur Zeiger auf `session` und kommen deshalb mit einer Vorwärtsdeklaration aus. So übersetzt der Nutzer den Code von Sitzung und Verbindung nie mit, und Änderungen daran erzwingen kein Neuübersetzen seines Codes.
]
