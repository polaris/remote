#import "../../../vorlage.typ": *

== Zu Kapitel 2: Grundlagen <antworten-2>

#fa(1)[Warum kann `remote` die serialisierten Argumente unverändert hinter den Kopf einer Nachricht stellen?][
Weil msgpack keine Länge über eine ganze Nachricht und keine Endmarken kennt. Ein Array kündigt in seinem Kopf nur an, wie viele Elemente folgen, und jedes Element ist ein vollständiger Wert. Die Anfrage `[0, 7, "add", [1, 2]]` besteht deshalb aus dem Kopf `94 00 07 a3 61 64 64`, der ein Array aus vier Elementen ankündigt und die ersten drei enthält, und dahinter dem vierten Element `92 01 02`, das `operator()` beim Binden erzeugt hat. Die Sitzung packt den Kopf erst, wenn sie die Nachrichten-ID kennt, und stellt die Parameter unverändert dahinter; die Verbindung schreibt beide Puffer hintereinander, ohne sie zu kopieren (@kap-protokoll-packen).
]

#fa(2)[Was ist der Unterschied zwischen einem `msgpack::object` und einem `msgpack::object_handle`?][
Ein `msgpack::object` ist eine kleine Sicht: ein Typfeld und eine Union mit einer Zahl oder Zeigern auf Elemente und String-Bytes. Es besitzt nichts; worauf es zeigt, liegt in einer Zone oder in einem Stück des Lesepuffers, das die Zone festhält. Ein `object_handle` bündelt das Wurzelobjekt mit dieser Zone und besitzt sie. Solange es lebt, ist der ganze Baum gültig; wird es zerstört, hängen alle Zeiger hinein. Deshalb hebt `remote` das Handle so lange auf, wie Sichten darauf gebraucht werden: in `incoming_call::message` für Name und Parameter einer Anfrage, in `pending_call::response` für das Ergebnis eines Aufrufs (@kap-lebensdauer-msgpack).
]

#fa(3)[Was garantiert ein Strand, was nicht, und wann führt `dispatch` Arbeit sofort aus, statt sie wie `post` einzureihen?][
Ein Strand garantiert, dass Arbeit, die über ihn läuft, nie gleichzeitig ausgeführt wird, auch wenn mehrere Threads den `io_context` betreiben, und dass Arbeit, die nacheinander mit `post` übergeben wurde, in dieser Reihenfolge läuft. Er garantiert nicht, auf welchem Thread sie läuft, und er schützt nichts, was nicht über ihn läuft: Ein Completion Handler, der an einen anderen Executor gebunden ist, läuft daneben. `dispatch` führt Arbeit sofort aus, wenn der aufrufende Thread schon im Strand läuft, und reiht sie sonst wie `post` ein. `remote` nutzt das beim Start jedes Aufrufs: Ein Handler, der die andere Seite zurückruft, läuft schon auf dem Strand, und sein Aufruf geht sofort hinaus, vor allem, was er danach sendet.
]

#fa(4)[Warum ist es gefährlich, wenn eine Coroutine einen Parameter als Referenz nimmt?][
Weil im Frame der Coroutine nur die Referenz liegt, nicht das Objekt. Eine `awaitable` beginnt erst, wenn jemand sie erwartet oder startet, und sie setzt nach jedem `co_await` später fort. Bis dahin kann das Objekt zerstört sein: Ein temporäres Argument stirbt am Ende des Ausdrucks, der die Coroutine mit `co_spawn` startet, ein Objekt des Aufrufers, wenn dessen Funktion zurückkehrt. Die Coroutine liest dann hängende Referenzen, ohne dass der Compiler warnt. Deshalb nehmen die Coroutinen in `remote` ihre Parameter per Wert und die Objekte, die sie am Leben halten müssen, als `std::shared_ptr` per Wert (@kap-lebensdauer-coroutinen).
]

#fa(5)[Warum meldet `remote` Fehler als `std::exception_ptr` und nicht als `error_code`?][
Weil ein Fehler der anderen Seite eine Meldung mitbringt, etwa den Text der Ausnahme, die der Handler geworfen hat, und ein `error_code` nur einen Code tragen kann. Eine `boost::system::system_error` hinter einem `exception_ptr` hält Code und Meldung zusammen. Mit `use_awaitable`, `deferred` oder `use_future` wird sie geworfen, und der Code lässt sich weiter mit den Bedingungen `retryable` und `not_executed` vergleichen (@kap-fehler).
]

#fa(6)[Welche Eigenschaften kann ein Completion Handler zugeordnet haben, und was verspricht eine Operation, die sich an die Regeln von Asio hält?][
Für `remote` zählen drei: der zugeordnete Executor, auf dem der Handler laufen will, der zugeordnete Allocator, mit dem die Operation ihren Speicher belegt, und der Cancellation Slot, über den sie abgebrochen werden kann. Eine Operation nach den Regeln von Asio ruft den Handler auf seinem Executor auf, nie innerhalb der Funktion, die sie startet, gibt ihren Speicher frei, bevor sie den Handler aufruft, hält Arbeit auf dem Executor des Handlers, solange sie läuft, und lässt sich über den Slot abbrechen, soweit sie die verlangte Art des Abbruchs unterstützt. `async_call` hält alle fünf Regeln ein, und für jede gibt es einen Test; `async_next` ist nach demselben Muster gebaut (@kap-grundlagen-compose).
]

#fa(7)[Auf welchem Thread läuft der erste Schritt einer mit `async_compose` gebauten Operation, auf welchem die späteren, und was folgt daraus für `self.complete`?][
Der erste Schritt läuft, sobald das Token die Operation anstößt, bei einem Callback also noch in der initiierenden Funktion, mit `co_await` beim Warten; in beiden Fällen auf dem Thread des Aufrufers, nicht erst auf dem Executor des Handlers. Die späteren Schritte laufen dort, wo die Zwischenoperationen ihren Handler aufrufen: auf dem Executor, der `self` zugeordnet ist, also dem des Handlers oder, ohne eigenen, dem ersten Executor, den `async_compose` bekommen hat. `remote` bindet seine Schritte auf dem Strand eigens an den Strand. `self.complete` ruft den Handler direkt auf, ohne Warteschlange. Daraus folgt zweierlei: Wer schon im ersten Schritt fertig ist, darf `complete` nicht sofort aufrufen, sondern muss erst einen Schritt einreihen; und `complete` darf nur auf dem Executor des Handlers laufen. `remote` kehrt deshalb vor dem Abschluss mit `dispatch` auf diesen Executor zurück, und ein Aufruf, der sofort scheitert, geht erst über den Strand (Test „calls that fail right away do not complete before async_call returns“).
]

#fa(8)[Was unterscheidet terminalen, partiellen und totalen Abbruch, und warum nimmt `async_call` keinen totalen Abbruch an, `async_next` aber schon?][
Nach einem terminalen Abbruch kann man das Objekt der Operation nur noch schließen oder zerstören. Nach einem partiellen ist es in einem bekannten Zustand und weiter nutzbar, die Operation kann aber schon Folgen gehabt haben. Nach einem totalen ist es, als hätte die Operation nie begonnen. `async_call` kann das nicht versprechen: Die Anfrage ist vielleicht schon gesendet und der Handler auf der anderen Seite schon gelaufen, und `remote.cancel` kann nur den Handler abbrechen, nicht seine Wirkung zurücknehmen. Deshalb nimmt `async_call` terminalen und partiellen Abbruch an und übergeht den totalen. Ein abgebrochenes `async_next` dagegen hört nur auf zu warten: Kein Element geht verloren, das nächste kommt beim nächsten `async_next`, und der Stream ist, wie er war (Tests „calls support partial cancellation“, „calls ignore total cancellation“, „a cancelled async_next leaves its stream as it was“).
]
