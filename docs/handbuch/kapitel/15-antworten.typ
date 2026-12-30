#import "../../vorlage.typ": *

// One section per chapter; they stay out of the table of contents.
#show heading.where(level: 2): set heading(outlined: false)

// A question in bold, kept on the page together with the start of its answer.
#let fa(nr, frage, antwort) = {
  block(above: 1.3em, below: 0.55em, sticky: true,
    text(weight: "bold")[#numbering("1.", nr) #frage])
  antwort
}

= Antworten auf die Verständnisfragen <kap-antworten>

Dieses Kapitel beantwortet die Fragen am Ende der Kapitel 1 bis 14. Die Antworten sind knapp und verweisen auf die Stellen, die mehr erklären. Wer mit den Fragen lernen will, versucht es zuerst selbst, laut und ohne nachzusehen.

== Zu Kapitel 1: Überblick <antworten-1>

#fa(1)[Was prüft der Compiler bei `remote`, und was wird erst zur Laufzeit geprüft?][
Der Compiler prüft, ob der Handler auf dem Server mit den Argumenttypen der Prozedur aufrufbar ist und ob sein Ergebnis in den Ergebnistyp umwandelbar ist, und auf dem Client, ob sich die Argumente an `operator()` binden lassen. Zur Laufzeit prüft der Server, ob die Parameter einer Anfrage in Zahl und Typ zur Prozedur passen (`invalid_arguments`), und der Client, ob das Ergebnis in den erwarteten Typ passt (`invalid_result`). Das ist nötig, weil auf der anderen Seite ein anderes Programm stehen kann, gebaut mit einer anderen Version des Headers oder in einer anderen Sprache.
]

#fa(2)[Welche drei Schichten durchläuft ein Aufruf auf jeder Seite?][
Typisierte API (`procedure`, `invocation` bzw. die Typlöschung des Handlers), Endpunkt (`client` bzw. `server`) und Verbindung (`connection` mit `protocol`), dazwischen TCP (@abb-ueberblick).
]

#fa(3)[Warum braucht `remote` keine IDL und keinen Codegenerator?][
Weil die Signatur einer Prozedur im C++-Typ `procedure<R(Args...)>` steht. Ein gemeinsamer Header liefert beiden Seiten dasselbe Objekt, und Templates erzeugen daraus den Code zum Serialisieren, Prüfen und Aufrufen. Was eine IDL beschreiben würde, beschreibt das Typsystem.
]

#fa(4)[Wozu dient die Nachrichten-ID?][
Sie ordnet eine Antwort ihrer Anfrage zu. Weil der Server Anfragen nebenläufig bearbeitet und jede beantwortet, sobald sie fertig ist, kommen Antworten in beliebiger Reihenfolge. Ohne ID wäre Pipelining unmöglich.
]

#fa(5)[Warum liegen die Header unter `detail/` im öffentlichen Include-Verzeichnis?][
Weil `client.h` Templates enthält, die `detail/protocol.h` brauchen: `async_call` packt die Anfrage mit `pack_request`. `connection.h` binden nur Quelldateien ein; die öffentlichen Header kennen `connection` nur als Vorwärtsdeklaration.
]

== Zu Kapitel 2: Grundlagen <antworten-2>

#fa(1)[Warum kann `remote` die serialisierten Argumente unverändert in eine Nachricht kopieren?][
Weil msgpack-Werte sich selbst begrenzen. Der Kopf `94` kündigt vier Elemente an, und das vierte ist einfach der nächste vollständige Wert im Puffer. Ein bereits serialisiertes Array lässt sich deshalb anhängen, ohne es neu zu kodieren.
]

#fa(2)[Was ist der Unterschied zwischen einem `msgpack::object` und einem `msgpack::object_handle`?][
Ein `object` ist eine Sicht ohne Besitz: Typ und Union mit Zahl oder Zeiger. Ein `object_handle` besitzt zusätzlich die Zone, in der das Objekt und alles, worauf es zeigt, liegt. Stirbt das Handle, werden alle Objekte aus dieser Zone ungültig.
]

#fa(3)[Was garantiert ein Strand, und was garantiert er nicht?][
Er garantiert, dass Arbeit, die über ihn läuft, nie gleichzeitig ausgeführt wird, und dass sie in der Reihenfolge der Übergabe läuft. Er garantiert nicht, auf welchem Thread sie läuft, und er schützt nichts, was außerhalb des Strands berührt wird.
]

#fa(4)[Was ist der Unterschied zwischen `post` und `dispatch`?][
`post` stellt Arbeit immer in die Warteschlange. `dispatch` führt sie sofort aus, wenn der aufrufende Thread schon im Ziel-Executor läuft, sonst stellt es sie ein.
]

#fa(5)[Warum ist es gefährlich, wenn eine Coroutine einen Parameter als Referenz nimmt?][
Parameter werden in den Frame kopiert, bei einer Referenz nur die Referenz. Läuft die Coroutine nach einem `co_await` weiter, kann das Objekt längst zerstört sein. Sicher sind Werte und `shared_ptr` per Wert.
]

#fa(6)[Warum meldet `remote` Fehler als `std::exception_ptr` und nicht als `error_code`?][
Ein Fehler vom Server trägt eine Meldung, etwa den Text der Ausnahme im Handler. Eine `error_code` kann nur einen Code tragen. Eine `system_error` hinter einem `exception_ptr` trägt Code und Meldung, und die Signatur ergibt sich ohnehin aus `co_spawn`.
]

#fa(7)[Wie unterscheidet ein Timer zwischen „Zeit abgelaufen“ und „abgebrochen“?][
`async_wait` endet mit Erfolg, wenn die Zeit abgelaufen ist, und mit `operation_aborted`, wenn `cancel()` aufgerufen oder die Operation über ihren Cancellation Slot abgebrochen wurde.
]

== Zu Kapitel 3: Architektur <antworten-3>

#fa(1)[Welche vier Schichten hat `remote`, und was weiß jede von den anderen?][
Typisierte API, Endpunkte, Transport und Protokoll, Grundlage (Asio, msgpack, Fehlercodes). Jede kennt nur die Schichten darunter: Die API weiß nichts von Netzen, Transport und Protokoll wissen nichts von Clients, Servern oder Typen (@abb-schichten).
]

#fa(2)[Warum hält der Server seine Verbindungen nur als `weak_ptr`?][
Eine Verbindung soll leben, solange ihre Coroutinen laufen, und sterben, wenn sie enden. Die Tabelle braucht der Server nur, um bei `stop()` alle offenen Verbindungen zu finden. Ein `shared_ptr` hielte geschlossene Verbindungen am Leben, bis sie jemand austrägt.
]

#fa(3)[Was passiert mit `client_impl`, wenn der Nutzer den `client` zerstört, während ein Aufruf läuft?][
Es lebt weiter. Der Destruktor bittet nur um Schließen; die wartende Coroutine und die Leseschleife halten `shared_ptr` darauf. Die Leseschleife endet mit `operation_aborted`, der Aufruf scheitert mit diesem Code, und wenn die letzte Coroutine fertig ist, stirbt `client_impl` (@abb-zerstoeren).
]

#fa(4)[Warum ist `client` weder kopierbar noch verschiebbar?][
Kopieren hätte keine klare Bedeutung. Verschieben hinterließe einen Griff mit `impl_ == nullptr`, den jede Methode und der Destruktor prüfen müssten. Ohne Verschieben gibt es diesen Zustand nicht.
]

#fa(5)[Warum sind die Coroutinen statische Methoden mit einem Parameter `self`?][
Eine Methode als Coroutine hätte nur `this` im Frame, ohne Besitz. `std::shared_ptr<…> self` per Wert legt den Besitz in den Frame und hält das Objekt am Leben, solange die Coroutine läuft.
]

#fa(6)[Welche Teile von `remote` müssen in Headern stehen, und wie hält der Entwurf diese Teile klein?][
Alles, was von Typen des Nutzers abhängt: Argumente packen (`procedure::operator()`), Ergebnis umwandeln (`call<Result>`), Handler verpacken (`add_procedure`, `invoke`). Der Entwurf wechselt so früh wie möglich zu Bytes und msgpack-Objekten; `transact` und der ganze Server arbeiten typfrei in `.cpp`-Dateien.
]

== Zu Kapitel 4: Protokoll <antworten-4>

#fa(1)[Wie viele Bytes hat die Anfrage `add(1, 2)` mit msgid 7, und woraus bestehen sie?][
Zehn: `94` (Array mit 4), `00` (Anfrage), `07` (msgid), `a3 61 64 64` (`"add"`), `92 01 02` (`[1, 2]`).
]

#fa(2)[Warum darf `pack_request` die serialisierten Argumente einfach anhängen?][
Weil msgpack-Werte ihre Länge selbst tragen. Der Array-Kopf zählt Elemente, keine Bytes; das vierte Element ist der nächste vollständige Wert, egal wie er in den Puffer kam.
]

#fa(3)[Welche Gefahr bringt es, dass `request::method` ein `std::string_view` ist, und wie geht der Server damit um?][
Der View zeigt in die Zone der Nachricht und hängt, sobald das `object_handle` stirbt. Der Server gibt das Handle zusammen mit der Anfrage an `handle_request`, wo es als Parameter im Frame liegt, bis die Anfrage fertig ist.
]

#fa(4)[Was prüft `parse_message`, und was prüft es bewusst nicht?][
Es prüft die Form: Array, Typ, Zahl der Elemente, msgid als Zahl ohne Vorzeichen bis $2^32 - 1$, Methodenname als String, Parameter als Array. Den Inhalt von Parametern, Fehler und Ergebnis prüft es nicht; das können nur Server und Client, die die Typen kennen.
]

#fa(5)[Warum wird ein Fehlercode 8 (`timed_out`) vom Server beim Client zu `procedure_failed`?][
Nur die Codes 4, 5 und 6 beschreiben, was ein Server melden kann. `timed_out` beschreibt einen Zustand auf der Seite des Clients; käme er vom Server, wäre er irreführend. `make_exception` lässt deshalb nur 4, 5 und 6 durch.
]

#fa(6)[Warum ist die Reihenfolge der Argumente in `(packer.pack(args), ...)` festgelegt?][
Der Faltausdruck expandiert zu einer Kette des Komma-Operators, und der wertet von links nach rechts aus. Als Funktionsargumente wäre die Reihenfolge der Auswertung nicht festgelegt.
]

== Zu Kapitel 5: Verbindung <antworten-5>

#fa(1)[Warum zerlegt `receive()` zuerst und liest erst danach?][
Ein Lesevorgang kann mehrere Nachrichten liefern. Die übrigen liegen im Puffer. Läse `receive()` zuerst, würde es auf neue Bytes warten, obwohl eine fertige Nachricht bereitliegt, womöglich für immer, wenn die Gegenstelle auf deren Antwort wartet.
]

#fa(2)[Warum sind Unpacker und `message_size_` Mitglieder der Klasse und keine lokalen Variablen?][
Der Unpacker merkt sich den Stand einer halb zerlegten Nachricht und hält übrig gebliebene Bytes. Beides muss die einzelnen Aufrufe von `receive()` überdauern. `message_size_` gehört zu diesem Stand und muss mit ihm übereinstimmen.
]

#fa(3)[Wozu dient `pending`, und warum ist es null, wenn die Nachricht vollständig ist?][
Bei `str`, `bin` und `ext` verbraucht der Unpacker erst den Kopf und wartet auf die ganze Nutzlast; die gepufferten Bytes tauchen nicht in der Differenz auf. `pending` zählt sie mit, damit ein gestreamter großer Wert die Grenze nicht umgeht. Ist die Nachricht vollständig, gehören die Restbytes zur nächsten Nachricht.
]

#fa(4)[Wie konnten fünf Bytes den Unpacker 96 GiB anfordern lassen?][
`dd ff ff ff ff` ist der Kopf eines Arrays mit $2^32 - 1$ Elementen. msgpack fordert Speicher für alle Elemente an, sobald es den Kopf liest: rund vier Milliarden mal 24 Bytes.
]

#fa(5)[Warum reicht eine Grenze für die Elementzahl, die aus der Nachrichtengröße abgeleitet ist, nicht aus?][
Weil Köpfe verschachtelt sein können. Jede Ebene kostet nur ihre wenigen Bytes und fordert erneut für alle angekündigten Elemente an. Die Anforderung wächst mit Tiefe mal Elementzahl, deshalb gibt es `max_elements` und die feste Tiefe 32.
]

#fa(6)[Was sieht der Aufrufer, wenn der Server eine Anfrage wegen ihrer Größe ablehnt, und warum?][
Einen Transportfehler wie `eof` oder `connection_reset`, für alle Aufrufe dieser Verbindung. Der Server hat aus einer abgelehnten Nachricht keine msgid und kann keine Fehlerantwort schicken; er schließt die Verbindung.
]

#fa(7)[Warum verweisen nur Werte ab 64 KiB in den Lesepuffer?][
Ein Verweis hält den ganzen Puffer fest, solange die Anfrage läuft. Bei kleinen Werten wäre das ein Vielfaches ihrer Größe. Ab der Größe eines Lesevorgangs ist der festgehaltene Puffer höchstens ein kleines Vielfaches des Werts. Kleine Werte zu kopieren ist billig, weil die Umwandlung in die Argumenttypen ohnehin kopiert.
]

#fa(8)[Warum darf auf einem Socket nur ein `async_write` gleichzeitig laufen?][
`async_write` besteht aus mehreren `async_write_some`. Zwei gleichzeitige können ihre Teile verschränken, und auf der Leitung lägen Bruchstücke zweier Nachrichten durcheinander.
]

#fa(9)[Warum bleibt die Nachricht während des Schreibens vorn in der Queue?][
Damit ihr Puffer lebt, solange `async_write` darauf zeigt, und damit eine nicht leere Queue `send()` anzeigt, dass schon geschrieben wird. Ein eigenes Flag ist unnötig.
]

== Zu Kapitel 6: Client <antworten-6>

#fa(1)[Welcher Teil des Zustands von `client_impl` wird außerhalb des Strands berührt, und wie ist er geschützt?][
Nur `next_msgid_`: `async_call` holt die ID auf dem Thread des Aufrufers. Der Zähler ist ein `std::atomic` mit `fetch_add`.
]

#fa(2)[Warum ist es sicher, dass `pending_calls_` rohe Zeiger auf Objekte in Coroutinen-Frames enthält?][
`scope_exit` entfernt den Eintrag auf jedem Weg aus `transact`, auch wenn der Frame ohne Fortsetzen zerstört wird. Der Zeiger verschwindet also immer vor dem Objekt. Und alle Zugriffe auf die Tabelle laufen auf dem Strand.
]

#fa(3)[Wie unterscheidet `transact` eine Antwort, eine abgelaufene Frist und einen Abbruch?][
Über `done` und das Ergebnis des Wartens: `done` heißt Antwort (oder Fehler der Verbindung in `error`); nicht `done` mit Erfolg heißt Frist abgelaufen, also `timed_out`; nicht `done` mit `operation_aborted` heißt Abbruch (@tab-timer).
]

#fa(4)[Was passiert mit einer Antwort, die kommt, nachdem ihr Aufruf abgelaufen ist?][
Der Aufruf hat sich mit `scope_exit` ausgetragen. Die Leseschleife findet die msgid nicht und verwirft die Antwort. Spätere Aufrufe bekommen ihre eigenen Antworten.
]

#fa(5)[Warum gewinnt die Antwort, wenn sie gleichzeitig mit dem Ablauf der Frist kommt?][
Ist der Handler des Timers schon mit Erfolg eingereiht, wirkt `cancel()` nicht mehr. `transact` prüft nach dem Aufwachen aber zuerst `done`. Wurde die Antwort vor dem Fortsetzen eingetragen, liefert es sie aus.
]

#fa(6)[Warum würde `now() + milliseconds::max()` eine sofort abgelaufene Frist ergeben?][
`steady_clock` rechnet in Nanosekunden. Die Umrechnung und Addition laufen über, und das Ergebnis ist ein Zeitpunkt in der Vergangenheit. `deadline_after` vergleicht deshalb vorher in Millisekunden und nimmt `time_point::max()`.
]

#fa(7)[Warum wird die msgid auf dem Thread des Aufrufers vergeben, und warum genügt `memory_order_relaxed`?][
Weil `async_call` die vollständige Anfrage dort packt, und die ID steht darin. `relaxed` genügt, weil nur die Eindeutigkeit der Zahlen zählt; über den Zähler werden keine anderen Daten veröffentlicht.
]

#fa(8)[Warum führt `client.call()` auf dem einzigen Thread des `io_context` zum Deadlock?][
`call()` blockiert in `future::get()`. Die Coroutine, die das Future erfüllen würde, braucht einen Thread, der den `io_context` betreibt, und der einzige ist blockiert.
]

== Zu Kapitel 7: Server <antworten-7>

#fa(1)[Warum braucht der Server einen Mutex, der Client aber nicht?][
`connections_` und `stopped_` berühren der Strand des Acceptors, die Strands aller Verbindungen und `stop()` auf beliebigem Thread. Kein einzelner Strand deckt all das ab. Beim Client läuft alles Veränderliche auf einem Strand.
]

#fa(2)[Warum bindet der Konstruktor sofort, statt erst in `start()`?][
Damit Fehler wie ein belegter Port als Ausnahme aus dem Konstruktor kommen, wo der Nutzer sie fangen kann, und damit `local_endpoint()` sofort den Port kennt, auch bei Port 0.
]

#fa(3)[Wozu dient `std::decay_t<Args>` in `add_procedure`?][
Die Signatur darf Referenzen wie `const std::string &` enthalten. Umgewandelt und gespeichert werden aber Werte; `decay_t` macht daraus `std::string` für das Tupel der Argumente.
]

#fa(4)[Warum wird der Handler in einen `std::shared_ptr` gelegt?][
`std::function` verlangt kopierbare Funktionsobjekte. Ein Handler, der etwa einen `unique_ptr` fängt, ist es nicht. Der `shared_ptr` ist kopierbar, und alle Kopien teilen sich den Handler.
]

#fa(5)[Warum werden die Argumente vor dem Aufruf des Handlers umgewandelt, und was wäre sonst anders?][
Damit falsche Argumente als `invalid_arguments` gemeldet werden, bevor der Handler läuft. Wandelte erst die Coroutine um, käme der Fehler aus dem `co_await` und würde wie eine Ausnahme des Handlers zu `procedure_failed`.
]

#fa(6)[Welche vier Fälle deckt `invoke` ab, und warum übersetzt der Zweig mit `co_await` bei einem synchronen Handler nie?][
`void` oder nicht, mal synchron oder asynchron. Der verworfene Zweig eines `if constexpr` in einem Template wird nicht instanziiert; `co_await` auf einem `int` wird deshalb nie übersetzt.
]

#fa(7)[Warum darf `handlers_` ohne Lock gelesen werden?][
Geschrieben wird nur vor `start()`. `start()` übergibt die Annahme mit `co_spawn` an einen Executor; diese Übergabe stellt happens-before her. Alle Lesezugriffe folgen daraus, und danach schreibt niemand mehr.
]

#fa(8)[Welchen Wettlauf schließt die Prüfung von `stopped_` in der Annahmeschleife?][
Eine Verbindung, die angenommen wird, während `stop()` läuft. Ohne Prüfung würde sie nach dem Schließen aller Verbindungen eingetragen und bliebe offen. Unter dem Mutex sieht die Schleife `stopped_` und schließt sie sofort.
]

#fa(9)[Warum startet der Server für jede Anfrage eine eigene Coroutine?][
Damit ein Handler, der wartet, die Anfragen dahinter nicht aufhält (Head-of-Line-Blocking). Antworten gehen hinaus, sobald ihr Handler fertig ist, und Pipelining wird möglich.
]

== Zu Kapitel 8: Nebenläufigkeit <antworten-8>

#fa(1)[Wie viele Threads legt `remote` an, und wer entscheidet über die Parallelität?][
Keinen. Der Nutzer entscheidet, indem er `io_context::run()` auf einem oder mehreren Threads aufruft.
]

#fa(2)[Welche Daten schützt der Strand des Clients, welche ein Mutex, welche ein Atomic?][
Strand des Clients: `connection_` und `pending_calls_` (und über den Socket die Verbindung). Mutex: `connections_` und `stopped_` des Servers. Atomic: `next_msgid_` (@tab-zugriff).
]

#fa(3)[Warum ist `handlers_` ohne Lock sicher, und welche Rolle spielt `co_spawn` dabei?][
Nach dem Start schreibt niemand mehr. Die Übergabe in `co_spawn` synchronisiert: Was vor ihr geschrieben wurde, sehen alle Threads, die daraus hervorgehende Arbeit ausführen.
]

#fa(4)[Warum darf `fail_pending_calls` über `pending_calls_` laufen, obwohl die geweckten Coroutinen Einträge löschen?][
`cancel()` reiht das Aufwecken nur ein; Asio ruft Handler nie in der auslösenden Funktion auf. Die Coroutinen laufen auf demselben Strand und können erst beginnen, wenn die Schleife und die Leseschleife fertig sind.
]

#fa(5)[Was kostet ein synchroner Handler, der lange rechnet?][
Er hält den Strand seiner Verbindung: Keine andere Anfrage dieser Verbindung kommt voran, und die Leseschleife steht. Außerdem belegt er einen Thread des `io_context`.
]

#fa(6)[Wie schützt `kv_store` seine Daten, und warum sind die fangenden Lambdas dort sicher?][
Mit einem eigenen Strand: Jede Methode führt ihre Arbeit mit `co_spawn(strand_, lambda, use_awaitable)` dort aus. `co_spawn` mit einem Funktionsobjekt hält das Lambda am Leben, bis die Coroutine fertig ist, also auch seine Captures.
]

== Zu Kapitel 9: Lebensdauer und Speicher <antworten-9>

#fa(1)[Warum nehmen die Coroutinen `std::shared_ptr<…> self` per Wert statt `this` zu benutzen?][
`this` im Frame besitzt nichts. Die Kopie des `shared_ptr` im Frame hält das Objekt am Leben, solange die Coroutine läuft.
]

#fa(2)[Warum ist ein fangendes Lambda als Coroutine gefährlich, und warum ist es in `kv_store` sicher?][
Die Captures liegen im Lambda-Objekt, nicht im Frame. Stirbt das Lambda vor der Coroutine, hängen sie. In `kv_store` hält `co_spawn` das Lambda-Objekt bis zum Ende der Coroutine.
]

#fa(3)[Was passiert Schritt für Schritt, wenn ein `client` zerstört wird, während ein Aufruf wartet?][
Der Destruktor ruft `close()`, das per `dispatch` mit `shared_from_this()` auf den Strand geht und kehrt zurück. Auf dem Strand wird die Verbindung geschlossen, das Lesen endet mit `operation_aborted`, `fail_pending_calls` weckt den Aufruf, der mit `operation_aborted` scheitert. Wenn die letzte Coroutine endet, stirbt `client_impl` (@abb-zerstoeren).
]

#fa(4)[Warum hat `handle_request` einen Parameter, den es nie benutzt?][
Das `object_handle` hält die Zone am Leben, in die `req.method` und `req.params` zeigen. Es muss im Frame liegen, bis die Anfrage fertig ist.
]

#fa(5)[Warum ist der rohe Zeiger auf `pending_call` in der Tabelle sicher, auch wenn der `io_context` zerstört wird?][
Dann zerstört der `io_context` den Handler des Timers und damit den Frame. Dabei läuft der Destruktor des `scope_exit` und trägt den Eintrag aus; `self` liegt als Parameter im Frame und wird erst danach zerstört.
]

#fa(6)[Warum ist der `io_context` das erste Mitglied der Test-Fixture?][
Mitglieder werden in umgekehrter Reihenfolge zerstört. So stirbt der `io_context` zuletzt, nach Client und Server, deren Destruktoren noch Arbeit bei ihm einreihen.
]

#fa(7)[Welche Teile des Speichers einer Verbindung sind nicht begrenzt?][
Die Zahl der laufenden Anfragen auf dem Server und die Schreib-Queue. Es gibt keinen Gegendruck.
]

== Zu Kapitel 10: Fehler <antworten-10>

#fa(1)[Welche drei Teile machen `remote::error` zu einem Fehlercode von `boost::system`?][
Eine `error_category` mit Namen und Texten, `make_error_code(error)` im Namensraum `remote` (gefunden über ADL) und die Spezialisierung `is_error_code_enum<remote::error>`.
]

#fa(2)[Welche Fehler betreffen einen einzelnen Aufruf, welche alle Aufrufe einer Verbindung?][
Einzeln: `not_connected`, `msgid_in_use`, `timed_out`, Abbruch durch den Aufrufer, `unknown_procedure`, `invalid_arguments`, `procedure_failed`, `invalid_result`. Alle: `protocol_error`, `message_too_large`, Transportfehler und `operation_aborted` durch `close()` (@tab-fehler).
]

#fa(3)[Warum kann der Server einen Formatfehler nicht melden, und was sieht der Client stattdessen?][
Aus einer ungültigen Nachricht hat er keine msgid, an die er antworten könnte. Er schließt die Verbindung, und der Client sieht einen Transportfehler wie `eof`.
]

#fa(4)[Wie kommt der Text einer Ausnahme aus einem Handler beim Aufrufer an?][
`handle_request` fängt sie und schickt `[6, what()]`. `make_exception` macht daraus eine `system_error` mit `procedure_failed` und dem Text. `co_spawn` übergibt sie als `exception_ptr`, und `co_await` wirft sie; `what()` enthält den Text.
]

#fa(5)[Warum wirft `add_procedure` eine `std::logic_error` und keine `system_error`?][
Eine doppelte Registrierung oder eine Registrierung nach dem Start ist ein Programmierfehler, kein Fehler der Gegenstelle oder des Netzes. `logic_error` ist die übliche Ausnahme für verletzte Vorbedingungen.
]

#fa(6)[Wo verschluckt `remote` Fehler absichtlich, und warum?][
Bei Benachrichtigungen, weil sie keine Antwort haben, und in den Destruktoren, weil ein Destruktor nicht werfen darf. Dazu beendet ein Fehler die Leseschleife des Servers still, weil es niemanden gibt, dem er ihn melden könnte.
]

== Zu Kapitel 11: C++-Techniken <antworten-11>

#fa(1)[Wie zerlegt `procedure<int(int, int)>` seine Signatur, und welches Template der Standardbibliothek nutzt denselben Trick?][
Durch partielle Spezialisierung `procedure<Result(Args...)>`, die auf jeden Funktionstyp passt und `Result = int`, `Args = int, int` ableitet. `std::function` nutzt denselben Trick.
]

#fa(2)[Warum verhindert `consteval` einen hängenden `string_view`?][
Der Konstruktor muss zur Übersetzungszeit laufen, und das Ergebnis eines konstanten Ausdrucks darf nicht auf ein Objekt mit automatischer Lebensdauer zeigen. Nur Namen mit statischer Lebensdauer, praktisch Literale, sind möglich.
]

#fa(3)[Was bedeutet das `&&` hinter `with_timeout`, und warum darf die Methode deshalb verschieben?][
Die Methode gibt es nur für R-Werte. Ein R-Wert wird danach nicht mehr gebraucht, deshalb darf sie `*this` verschieben, statt die Bytes zu kopieren.
]

#fa(4)[Warum ist der verworfene Zweig von `if constexpr` wichtig für `invoke`?][
Er wird nicht instanziiert. Sonst müsste `co_await` auf dem Ergebnis eines synchronen Handlers übersetzen, und ein synchroner Aufruf mit `void` müsste ein Ergebnis haben.
]

#fa(5)[Was braucht eine `unordered_map`, damit `find` mit einem `string_view` sucht?][
Einen Hash mit `using is_transparent = void;`, der `string_view` hasht, und einen transparenten Vergleich wie `std::equal_to<>`.
]

#fa(6)[Wie findet `boost::system` die Funktion `remote::make_error_code`?][
Über argumentabhängige Suche: Das Argument hat den Typ `remote::error`, also sucht der Compiler auch im Namensraum `remote`.
]

== Zu Kapitel 12: Werkzeuge <antworten-12>

#fa(1)[Warum stecken Warnungen und Sanitizer in einem eigenen Schnittstellen-Ziel statt am Ziel `remote`?][
Damit sie nur für die eigenen Ziele gelten und nicht an Nutzer weitergegeben werden. Ein Nutzer, der `remote::remote` einbindet, soll nicht mit `-Werror` oder Sanitizern übersetzen müssen.
]

#fa(2)[Wozu dient `test_package`?][
Es prüft das installierte Conan-Paket aus Sicht eines Nutzers: `find_package`, Linken und ein Aufruf über die Schleife.
]

#fa(3)[Warum laufen die meisten Tests auf einem `io_context` mit einem einzigen Thread?][
Damit sie deterministisch sind: keine Parallelität, nur Verschränkung. Mehrere Threads prüfen eigene Tests und ThreadSanitizer.
]

#fa(4)[Warum gibt es `send_raw`, und warum sind die Zahlen in den Tests der Grenzen klein?][
Der Client schickt nur gültige Nachrichten; für ungültige oder böswillige Bytes braucht es einen eigenen Socket. Kleine Zahlen verhindern, dass eine riesige Anforderung an `bad_alloc` scheitert und so eine fehlende Grenze verdeckt.
]

#fa(5)[Wie kommen die Tests an den Zähler der msgid, ohne dass Nutzercode es kann?][
`client.h` erklärt `detail::client_test_access` zum Freund, definiert die Struktur aber nicht. Nur die Tests definieren sie.
]

#fa(6)[Warum ist `halt_on_error=1` bei ThreadSanitizer wichtig?][
Ohne die Option meldet TSan einen Wettlauf und läuft weiter. Der beschädigte Zustand kann den Test hängen lassen, statt ihn scheitern zu lassen.
]

== Zu Kapitel 13: Entscheidungen und Funde <antworten-13>

#fa(1)[Welche drei Entscheidungen hältst du für die wichtigsten, und warum?][
Eine mögliche Antwort: E1, Prozeduren als typisierte Objekte, weil sie die Identität der Bibliothek ausmacht; E23, ein Strand je Verbindung, weil sie die Nebenläufigkeit ohne Locks trägt; E14, der Timer als Signal, weil er Frist, Antwort und Abbruch elegant vereint. Gute Antworten begründen mit den Alternativen.
]

#fa(2)[Welcher Fund war der schwerste, und wie wurde er entdeckt?][
F1: Fünf Bytes ließen den Unpacker 96 GiB anfordern. Entdeckt im Review durch die Frage, wann msgpack Speicher anfordert, und bestätigt mit einem Test auf Byte-Ebene. Ein Fuzzer hätte ihn ebenfalls gefunden.
]

#fa(3)[Warum gehört zu einer Änderung der Grenzen eine neue Minor-Version?][
Sie ändert das Verhalten für bestehende Nutzer: Nachrichten, die vorher durchgingen, werden abgelehnt. Das CMake-Paket kennzeichnet mit `SameMinorVersion`, dass innerhalb einer Minor-Version Verträglichkeit gilt.
]

== Zu Kapitel 14: Ausblick <antworten-14>

#fa(1)[Wie ließe sich Gegendruck einbauen, und an welcher Stelle würde der Client ihn spüren?][
Die Leseschleife des Servers wartet ab einer Zahl laufender Anfragen, bevor sie weiterliest, und jede fertige Anfrage weckt sie. Der Client spürt es über TCP: Liest der Server nicht, füllt sich das Empfangsfenster, und das Senden des Clients stockt.
]

#fa(2)[Welche Abwägung steckt in einer Abstraktion des Transports über ein Template oder über Typlöschung?][
Ein Template ist ohne Laufzeitkosten, zieht aber den Code der Verbindung in die Header und vervielfacht ihn je Transport. Typlöschung hält ihn in einer Quelldatei, kostet aber einen indirekten Aufruf je Operation.
]

#fa(3)[Warum ist die gründliche Lösung für den Überlauf der msgid aufwendiger als der Fehler `msgid_in_use`?][
Die ID steht schon in den Bytes, die `async_call` auf dem Thread des Aufrufers packt. Eine freie ID auf dem Strand zu wählen, verlangt, den Kopf der Anfrage erst dort zu packen, und das ändert die Aufteilung zwischen Header und Quelldatei.
]
