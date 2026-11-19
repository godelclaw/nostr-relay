; Nostr event helpers from GödelClaw’s CeTTa Nostr bridge. See LICENSE.nostr.
!(import! &self (library crypto))
!(import! &self (library json))
!(import! &self (library str))
!(import! &self (library system))
(= (nostr:kind-auth) 22242)
; A field of a JSON object as Python's json.loads keeps it: the last of
; duplicate keys, or nostr:missing.
(= (nostr:field $object $key)
   (case (json:get-last $object $key)
     (((JsonFoundV1 $index $value) $value)
      ($absent nostr:missing))))

(= (nostr:is-text $value) (== (get-type $value) String))

(= (nostr:is-hex $value $length)
   (if (nostr:is-text $value)
       (if (== (str:byte-length $value) $length)
           (if (str:is-all-in xdigit $value) (== $value (str:lower $value)) false)
           false)
       false))

; An integer, not a float with an integral value.
(= (nostr:is-integer $value)
   (if (== (get-type $value) Number)
       (== (str:number->string $value) (str:number->string (floor-math $value)))
       false))

(= (nostr:all-text $items)
   (if (== $items ()) true
     (if (nostr:is-text (car-atom $items)) (nostr:all-text (cdr-atom $items)) false)))

(= (nostr:tag-lists $tags)
   (if (== $tags ()) true
     (case (car-atom $tags)
       (((JsonArray $items) (if (nostr:all-text $items) (nostr:tag-lists (cdr-atom $tags)) false))
        ($other false)))))

(= (nostr:items $array)
   (case $array
     (((JsonArray $items) $items)
      ($other ()))))

(= (nostr:member $value $items)
   (if (== $items ()) false
     (if (== (car-atom $items) $value) true (nostr:member $value (cdr-atom $items)))))

; ── events (NIP-01) ─────────────────────────────────────────────────────────
; SHA-256 of [0, pubkey, created_at, kind, tags, content], written as
; JSON.stringify and json.dumps(separators=(",", ":"), ensure_ascii=False)
; write it.
(= (nostr:serialization $pubkey $created $kind $tags $content)
   (json:stringify-python-with (JsonArray (0 $pubkey $created $kind $tags $content))
     ((ensure-ascii False) (separators "," ":"))))

(= (nostr:event-id $pubkey $created $kind $tags $content)
   (str:sha256 (nostr:serialization $pubkey $created $kind $tags $content)))

; Whole seconds, an integer in every dialect: floor-math answers a float
; for a float under HE and Prime.
(= (nostr:now)
   (str:string->number (car-atom (str:split "." (str:number->string (floor-math (system:wall-time)))))))

(= (nostr:public-key $secret) (crypto:xonly-public-key $secret))
(= (nostr:tag-value $name $items)
   (if (== $items ()) ()
     (if (== (car-atom $items) $name)
         (let $rest (cdr-atom $items) (if (== $rest ()) () (car-atom $rest)))
         ())))

(= (nostr:tag-values-in $tags $name)
   (if (== $tags ()) ()
     (let* (($value (nostr:tag-value $name (nostr:items (car-atom $tags))))
            ($rest (nostr:tag-values-in (cdr-atom $tags) $name)))
       (if (== $value ()) $rest (cons-atom $value $rest)))))

; The second element of each tag with this name, in order.
(= (nostr:tag-values $event $name)
   (nostr:tag-values-in (nostr:items (nostr:field $event "tags")) $name))

; ── mail ────────────────────────────────────────────────────────────────────
(= (nostr:compact $value)
   (json:stringify-python-with $value ((ensure-ascii False) (separators "," ":"))))
