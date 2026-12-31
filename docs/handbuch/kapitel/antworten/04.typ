#import "../../../vorlage.typ": *

== Zu Kapitel 4: Das Protokoll <antworten-4>

#fa(1)[Wie viele Bytes hat die Anfrage `add(1, 2)` mit msgid 7, und welche davon packt die Sitzung, welche `procedure::operator()`?][
Zehn: `94 00 07 a3 61 64 64 92 01 02`. Die ersten sieben packt die Sitzung mit `pack_request_header`, sobald sie auf dem Strand die Nachrichten-ID vergibt: `94` für ein Array aus vier Elementen, `00` für eine Anfrage, `07` für die ID und `a3 61 64 64` für den Namen `"add"`. Die letzten drei, `92 01 02`, das Array `[1, 2]`, hat `procedure::operator()` schon beim Binden auf dem Thread des Aufrufers erzeugt (@abb-bytes-anfrage).
]

#fa(2)[Warum darf eine Nachricht aus einem Kopf und einer schon serialisierten Nutzlast in zwei Puffern bestehen, und was gewinnt `remote` dadurch?][
Weil msgpack keine Rahmen um Nachrichten kennt: Eine Nachricht ist eine Folge vollständiger Werte, und der Kopf kündigt ein Array aus vier Elementen an, dessen viertes die Nutzlast ist. Der Leser sieht nur Bytes und kann nicht erkennen, aus wie vielen Puffern sie geschrieben wurden. `remote` gewinnt dadurch, dass es Argumente und Ergebnisse genau einmal serialisiert und nie kopiert: Die Argumente entstehen beim Binden, der Kopf erst auf dem Strand, wenn die ID feststeht; das Ergebnis eines Handlers geht unverändert hinter den Kopf der Antwort. Ein Aufruf, der erneut gesendet werden darf, teilt seine Parameter über `shared_payload` zwischen allen Versuchen. Und die Verbindung schreibt viele Nachrichten mit einem sammelnden Schreiben, was den Durchsatz gepipelineter Aufrufe deutlich hob (@kap-werkzeuge-benchmark).
]

#fa(3)[Welche Gefahr bringt es, dass `request::method` ein `std::string_view` ist, und wie geht die Sitzung damit um?][
Der Name zeigt in die Bytes der empfangenen Nachricht und ist nur gültig, solange deren `object_handle` lebt; danach hängt er. Die Sitzung hebt das Handle deshalb in `incoming_call::message` auf, so lange, wie der Aufruf läuft, sodass Name und Parameter gültig bleiben, während der Handler arbeitet. Gesucht wird in der Handler-Tabelle direkt mit dem `std::string_view`, dank `transparent_string_hash` ohne einen `std::string` anzulegen. In der Gegenrichtung kopiert `async_call` den Namen in einen `std::string`, weil die `invocation` und der String, auf den ihr Name zeigt, fort sein können, wenn der Aufruf auf dem Strand startet.
]

#fa(4)[Was prüft `parse_message`, und was prüft es bewusst nicht?][
Es prüft die Form: ein Array, dessen erstes Element eine nicht negative ganze Zahl ist; Typ 0 oder 1 mit genau vier Elementen, Typ 2 mit genau drei; eine Nachrichten-ID, die in 32 Bit passt; einen Methodennamen, der ein String ist; Parameter, die ein Array sind. Alles andere meldet es als `protocol_error`. Bewusst nicht prüft es, ob es die Prozedur gibt, ob die Parameter in Zahl und Typ passen, ob Fehler und Ergebnis einer Antwort eine bestimmte Form haben, ob die ID zu einem wartenden Aufruf gehört und ob die Parameter einer Erweiterung stimmen. Das prüft jeweils die Schicht, die die Bedeutung kennt: die Sitzung, die Typlöschung des Handlers, `make_exception`, die Umwandlung des Ergebnisses und die `parse_`-Funktionen der Erweiterungen. Die Grenzen für Größe und Anzahl der Elemente prüft schon die Verbindung.
]

#fa(5)[Warum wird ein Fehlercode 8 (`timed_out`) der anderen Seite beim Aufrufer zu `procedure_failed`, ein Code 10 (`overloaded`) aber nicht?][
`make_exception` übernimmt nur die Codes, die zum Leitungsformat gehören: 4, 5, 6, 10 und 11. Alle anderen beschreiben etwas, das auf der anderen Seite geschah, nicht diesen Aufruf. Ein `timed_out` von dort heißt etwa, dass ein Aufruf des Handlers zu lange brauchte; der Handler ist gelaufen und gescheitert. Käme der Code durch, hielte der Aufrufer ihn für die eigene Zeitgrenze, und weil `timed_out` zu `retryable` gehört, könnte er den Aufruf sogar erneut senden. Code 10 dagegen bedeutet genau für diesen Aufruf: Die andere Seite hat ihn abgelehnt, ohne den Handler zu starten. Er gehört zu `retryable` und `not_executed`, und der Client darf den Aufruf erneut senden, auch wenn die Prozedur nicht idempotent ist (@kap-fehler-bedingungen, @kap-client-wiederholen).
]

#fa(6)[Wie verhindert `procedure`, dass `add(1.5, 2)` übersetzt, obwohl `operator()` seine Parameter als `const Args &...` nimmt?][
Mit einer zweiten, gelöschten Überladung: einem Template über beliebige Typen `Ts...`, das nur dann in Frage kommt, wenn die Anzahl stimmt und mindestens ein Argument einengend umgewandelt würde. Bei `add(1.5, 2)` wird `Ts` zu `double, int` deduziert; das Template passt exakt und schlägt damit `operator()(const int &, const int &)`, das eine Umwandlung bräuchte. Weil es gelöscht ist, übersetzt der Aufruf nicht. Ob eine Umwandlung einengt, erkennt das Concept `narrowing` daran, dass eine Initialisierung mit geschweiften Klammern sie ablehnt. Ein Test sichert das mit `static_assert(!callable_with<decltype(add), double, int>)` ab.
]

#fa(7)[Welche vier Erweiterungen setzt `remote` auf msgpack-rpc, und warum sind drei davon Benachrichtigungen und eine eine Prozedur?][
`remote.cancel` mit `[msgid]` bittet die andere Seite, den Handler eines Aufrufs abzubrechen. `remote.credit` mit `[msgid, n]` gibt dem Schreiber eines Streams Platz für `n` weitere Elemente. `remote.item` mit `[msgid, element]` trägt ein Element eines Streams. `remote.procedures` ist eine Prozedur ohne Argumente, deren Ergebnis die Namen aller Prozeduren der Seite sind. Die ersten drei sind Signale zu einem Aufruf, den die `msgid` schon benennt, und brauchen keine Antwort; eine Antwort bräuchte eine eigene ID und verdoppelte den Verkehr. Als Benachrichtigungen stören sie zudem keine Implementierung, die sie nicht kennt. `remote.procedures` dagegen ist eine Frage, die eine Antwort braucht, also eine gewöhnliche Anfrage; eine Seite, die sie nicht kennt, antwortet mit einem Fehler, und der Aufrufer sieht einen gewöhnlichen gescheiterten Aufruf.
]

#fa(8)[Warum kann kein Nutzer einen Handler unter einem Namen registrieren, der mit `remote.` beginnt, und wie wird das erzwungen?][
Weil `remote` diese Namen für sich braucht: Die Sitzung behandelt `remote.cancel`, `remote.credit` und `remote.item` selbst, bevor sie einen Handler sucht, `remote.procedures` registriert `remote` selbst, und künftige Erweiterungen sollen hinzukommen können, ohne mit Prozeduren der Nutzer zusammenzustoßen. Erzwungen wird das beim Übersetzen: Jede Überladung von `add_procedure`, bei Server und Client, trägt die Bedingung `(!detail::reserved_name(Name.view()))`, und weil der Name im Typ der Prozedur steht, kann der Compiler sie prüfen. Es ist eine Bedingung und kein `static_assert`, damit Tests mit einem Concept prüfen können, dass die Registrierung nicht übersetzt: `static_assert(!registrable<decltype(reserved), void (*)()>)`.
]
