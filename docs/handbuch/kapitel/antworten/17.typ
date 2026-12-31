#import "../../../vorlage.typ": *

== Zu Kapitel 17: Grenzen und Ausblick <antworten-17>

#fa(1)[Wie löst 0.4.0 den Gegendruck, den 0.3.0 als Grenze nannte, warum hält eine Seite, die selbst auf Antworten wartet, das Lesen nicht an, und wie bleiben die Ablehnungen trotzdem begrenzt?][
Eine Sitzung bearbeitet höchstens `max_in_flight` eingehende Aufrufe; jeder belegt einen Platz, bis seine Antwort geschrieben ist. An der Grenze wartet die Leseschleife, bis ein Platz frei wird. Liest sie nicht, füllt sich das Empfangsfenster von TCP, und die Gegenseite wird beim Senden gebremst. Wartet die Seite aber selbst auf Antworten oder auf Kredit für einen Stream, den sie bedient, darf sie nicht aufhören zu lesen, denn nur die Leseschleife stellt beides zu. Ruft ein Handler die Gegenseite zurück, würden sonst beide Seiten aufeinander warten. Dann liest sie weiter, lehnt Anfragen über der Grenze mit `overloaded` ab und verwirft Benachrichtigungen. Eine Ablehnung belegt keinen Platz; in 0.4.0 wuchsen die Ablehnungen deshalb ohne Grenze, wenn die Gegenseite weiter Anfragen schickte und nichts las (F34). Seither zählt die Sitzung die ungeschriebenen Ablehnungen und schließt die Verbindung, bevor es mehr als `max_queued_refusals` werden. Das Lesen anzuhalten ginge nicht, aus demselben Grund, aus dem sie weiterliest, und eine unbeantwortete Anfrage ließe ihren Aufrufer warten. Ähnlich lag der Kredit: Gewährte die Gegenseite einem Stream mehr, als sie las, wuchsen seine Elemente in der Queue. Seither wartet ein Stream auch, solange `stream_window` seiner Elemente ungeschrieben sind (F41).
]

#fa(2)[Welche Abwägung steckt in einer Abstraktion des Transports über ein Template oder über Typlöschung, und wie hat `remote` entschieden?][
Ein Template kostet zur Laufzeit nichts, zieht aber den Code von Verbindung, Sitzung und Client in die Header und übersetzt ihn für jeden Stromtyp neu; der Typ des Stroms stünde in allen Schnittstellen. Typlöschung hält den Code in der Bibliothek und den Typ aus den Schnittstellen, kostet aber je Vorgang einen indirekten Aufruf und einen typgelöschten Handler. `remote` löscht den Typ mit `any_stream`, nimmt TCP aber aus: Ein `tcp::socket` liegt direkt im Objekt, sodass der häufige Fall nichts zahlt; andere Ströme kosten etwa fünf Prozent.
]

#fa(3)[Warum verbindet sich ein Client über TLS nicht von selbst neu, und wie ließe sich das ändern?][
Neu verbinden kann der Client nur, was er selbst hergestellt hat: eine TCP-Verbindung zu dem Endpunkt oder Hostnamen aus `async_connect`. Eine TLS-Verbindung bekommt er fertig über `attach`, nach dem Handshake, und weiß nicht, wie sie entstand. Eine Fabrik für Verbindungen, eine asynchrone Funktion, die einen neuen verbundenen Strom liefert, könnte die Coroutine des Wiederverbindens aufrufen. Dafür muss man eine asynchrone Funktion mit Completion Token typlöschen.
]

#fa(4)[Warum kann ein Generator nicht zwischen zwei Elementen warten, und was bietet `remote` stattdessen?][
Der `promise_type` von `generator` löscht `await_transform`, sodass `co_await` im Rumpf nicht übersetzt. Der Generator ist bewusst synchron und träge: Die Sitzung holt ein Element, wenn Kredit da ist, und bekommt es sofort. Könnte er warten, wäre schon das Holen eines Elements eine asynchrone Operation mit eigenem Executor, Abbruch und eigener Frist. Stattdessen kann ein Handler vor dem ersten Element warten, indem er `awaitable<generator<U>>` zurückgibt, und ein Generator, der blockiert, kann mit seinem Handler auf einem eigenen Executor laufen.
]

#fa(5)[Warum wäre eine Frist, die über die Leitung geht, eine Dauer und keine Uhrzeit?][
Die Uhren zweier Rechner laufen nicht gleich. Eine Uhrzeit des Aufrufers bedeutete auf der Gegenseite je nach Abweichung der Uhren etwas anderes. Eine Dauer bezieht sich auf den Moment des Empfangs und braucht keine gemeinsame Uhr. Sie ist um die Laufzeit der Nachricht zu lang, was die Gegenseite eher großzügig als zu streng macht; die eigentliche Frist überwacht weiter der Aufrufer, der bei Ablauf `remote.cancel` schickt.
]
