#import "../../../vorlage.typ": *

== Zu Kapitel 6: Sitzung <antworten-6>

#fa(1)[Wodurch unterscheiden sich Client und Server noch, wenn beide dieselbe Sitzung verwenden, und warum können beide gleichzeitig Aufrufe mit der ID 0 haben?][
Nur darin, wie sie Sitzungen anlegen und was sie tun, wenn eine endet. Der Client hat höchstens eine Sitzung auf seinem Strand, ersetzt sie bei `connect` und `attach` und verbindet sich nach ihrem Ende gegebenenfalls neu. Der Server legt je Verbindung eine Sitzung auf einem neuen Strand an und trägt sie nach ihrem Ende aus. Jede Seite vergibt die IDs ihrer eigenen Aufrufe, beide ab 0. Eine Anfrage landet in `incoming_` des Empfängers, eine Antwort in seinen `calls_`; die beiden IDs 0 stehen in verschiedenen Tabellen und kommen sich nicht in die Quere.
]

#fa(2)[Warum bleibt die ID eines aufgegebenen Aufrufs belegt, und wann wird sie frei?][
Die andere Seite beantwortet jede Anfrage, auch eine abgebrochene, also kommt die Antwort irgendwann. Wäre die ID schon wieder vergeben, etwa nachdem der Zähler herumgelaufen ist, hielte die Sitzung die späte Antwort für die des neuen Aufrufs. Deshalb bleibt der Eintrag mit `call = nullptr` stehen, und `allocate_msgid` überspringt die ID. Frei wird sie, wenn die späte Antwort ankommt, die `on_response` dann verwirft, oder wenn die Verbindung endet.
]

#fa(3)[Wann zählt ein eingehender Aufruf zu den Aufrufen in Bearbeitung, und warum bis zum Schreiben seiner Antwort und nicht nur bis zum Ende seines Handlers?][
Ab dem Anlegen seiner `incoming_call` in `dispatch`. Eine Anfrage zählt, bis ihre Antwort geschrieben ist, eine Benachrichtigung, bis ihr Handler fertig ist. Zählte eine Anfrage nur bis zum Ende ihres Handlers, könnte eine Gegenseite, die ihre Antworten nicht liest, beliebig viele fertige Antworten in der Queue dieser Seite auflaufen lassen. Damit trotzdem der Speicher der Anfrage früh frei wird, ist der Platz ein eigenes Token, das die Antwort in `keep_alive` mitnimmt.
]

#fa(4)[Warum darf der Leser nicht pausieren, solange diese Seite auf eigene Antworten wartet, und was geschieht dann mit Aufrufen über dem Limit?][
Nur der Leser kann diese Antworten empfangen. Ein Handler, der die andere Seite zurückruft, hält einen Platz und wartet auf die Antwort seines Rückrufs; pausierte der Leser am Limit, bliebe die Antwort ungelesen, und der Platz würde nie frei: eine Verklemmung. Dasselbe gilt für einen Stream, der auf Kredit wartet. Liest der Leser deshalb am Limit weiter, lehnt er neue Anfragen mit `overloaded` ab und verwirft neue Benachrichtigungen; die Benachrichtigungen von `remote` selbst behandelt er weiter.
]

#fa(5)[Warum lehnt die Sitzung Aufrufe am Limit ab, statt sie einzureihen, und was kann der Aufrufer mit `overloaded` anfangen?][
Eingereihte Aufrufe kosteten Speicher ohne Grenze, und ein verschachtelter Rückruf in eine Seite am Limit wartete auf einen Platz, den sein eigener Aufrufer hält. Eine Ablehnung kostet nur eine kurze Fehlerantwort, und damit auch die Ablehnungen begrenzt bleiben, schließt die Sitzung die Verbindung, wenn mehr als `max_queued_refusals` ungeschrieben warten. `overloaded` erfüllt `retryable` und `not_executed`: Der Aufrufer weiß, dass nichts ausgeführt wurde, und kann den Aufruf gefahrlos wiederholen; ein Client mit `max_attempts > 1` tut das selbst nach einer Wartezeit.
]

#fa(6)[Wie erreicht ein Abbruch den Handler auf der anderen Seite, und warum ist `remote.cancel` eine Benachrichtigung?][
Der Aufrufer gibt auf, `abandon_call` trägt den Aufruf aus und schickt `remote.cancel` mit seiner ID. Die andere Seite findet die Anfrage in `incoming_`, setzt `cancelled` und löst das Signal aus, dessen Slot an die Coroutine des Handlers gebunden ist; die Operation, auf die der Handler wartet, endet mit `operation_aborted`. Ein synchroner Handler fragt `context::cancelled()` ab. Eine Benachrichtigung ist gültiges msgpack-rpc: Andere Implementierungen verwerfen sie als Benachrichtigung einer unbekannten Prozedur, statt die Verbindung für kaputt zu halten.
]

#fa(7)[Warum beantwortet die Sitzung auch abgebrochene Anfragen?][
Weil erst die Antwort die ID beim Aufrufer freigibt. Der Aufrufer hält die ID eines aufgegebenen Aufrufs belegt, bis ihre Antwort kommt; ohne Antwort bliebe sie bis zum Ende der Verbindung belegt. So brauchen Abbruch und Antwort keine weitere Abmachung zwischen den Seiten.
]

#fa(8)[Woran erkennt eine auslaufende Sitzung, dass alle Antworten geschrieben sind, und warum schließt sie mit `close_when_written()`?][
Daran, dass `in_flight_` null ist: Ein Platz wird erst frei, wenn die Antwort geschrieben ist, die ihn trägt. Danach können in der Queue nur noch Ablehnungen mit `shutting_down` stehen. `close_when_written()` schließt erst, wenn auch sie geschrieben sind, damit die andere Seite erfährt, dass ihre letzten Aufrufe nicht ausgeführt wurden und wiederholt werden können.
]
