!(import! &self (library sqlite))

(= (relay:open-store $db)
   (case (sqlite:query $db "PRAGMA journal_mode=WAL" () 5000)
     (((sqlite:result $columns (("wal")) $changed $rowid)
       (sqlite:transaction $db "immediate"
         ((sqlite:statement "CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, pubkey TEXT NOT NULL, kind INTEGER NOT NULL, created_at INTEGER NOT NULL, json TEXT NOT NULL)" ())
          (sqlite:statement "CREATE TABLE IF NOT EXISTS tags (id TEXT NOT NULL, k TEXT NOT NULL, v TEXT NOT NULL)" ())
          (sqlite:statement "CREATE INDEX IF NOT EXISTS tags_kv ON tags (k, v)" ())
          (sqlite:statement "CREATE INDEX IF NOT EXISTS tags_id ON tags (id)" ())
          (sqlite:statement "CREATE INDEX IF NOT EXISTS events_pk ON events (pubkey, created_at)" ())
          (sqlite:statement "CREATE INDEX IF NOT EXISTS events_kind ON events (kind, created_at)" ()))
         5000))
      ($error $error))))

; Store the event and its tag entries in a single transaction. On kind 5,
; the same transaction removes only the author's named events and tags.
; The duplicate guard covers deletion as well as insertion.
(= (relay:deletions $id $key $targets)
   (let* (($params (cons-atom $key (relay:append $targets ($id))))
          ($condition (relay:cat ("pubkey=? AND id IN (" (relay:placeholders $targets)
                                 ") AND NOT EXISTS (SELECT 1 FROM events WHERE id=?)"))))
     ((sqlite:statement (str:join "" ("DELETE FROM tags WHERE id IN (SELECT id FROM events WHERE " $condition ")")) $params)
      (sqlite:statement (str:join "" ("DELETE FROM events WHERE " $condition)) $params))))

; Bind tag text directly so a NUL inside a name or value keeps its identity.
; Every indexed tag inserts one row, so changes() carries a successful event
; insert through the entire tag list. A duplicate event leaves it zero.
(= (relay:index-tag $id (JsonArray $items))
   (if (< (size-atom $items) 2) ()
     (let ($name $value) ((index-atom $items 0) (index-atom $items 1))
       (if (== (str:char-length $name) 1)
         (sqlite:statement "INSERT INTO tags (id,k,v) SELECT ?,?,? WHERE changes()=1" ($id $name $value))
         ()))))
(= (relay:index-tags $id $items $at $statements)
   (if (>= $at (size-atom $items)) (relay:reverse $statements ())
     (let $statement (relay:index-tag $id (index-atom $items $at))
       (relay:index-tags $id $items (+ $at 1)
         (if (== $statement ()) $statements (cons-atom $statement $statements))))))

(= (relay:store $db (RelayEvent $id $key $sig $created $kind $fields $content) $json)
   (let* (($items (nostr:items $fields))
          ($removals (if (== $kind 5) (relay:deletions $id $key (nostr:tag-values-in $items "e")) ()))
          ($write (sqlite:statement "INSERT OR IGNORE INTO events (id,pubkey,kind,created_at,json) VALUES (?,?,?,?,?)"
                   ($id $key $kind $created $json)))
          ($tags (relay:index-tags $id $items 0 ())))
     (case (sqlite:transaction $db "immediate" (relay:append $removals (cons-atom $write $tags)) 5000)
       (((sqlite:committed $results)
         (case (index-atom $results (size-atom $removals))
           (((sqlite:result $columns $rows 0 $rowid) RelayDuplicate)
            ((sqlite:result $columns $rows 1 $rowid) RelayStored)
            ($unexpected (RelayStorageError $unexpected)))))
        ($error (RelayStorageError $error))))))

; Filter fields are compiled once into data for both history and live delivery.
(= (relay:filter-key $key)
   (case $key (("ids" ById) ("authors" ByAuthor) ("kinds" ByKind)
               ("since" Since) ("until" Until) ("limit" Limit)
               ($other OtherFilter))))

(= (relay:tag-key $key)
   (if (== (str:char-length $key) 2) (str:starts-with $key "#") false))

(= (relay:hex-keys $items $at)
   (if (>= $at (size-atom $items)) true
     (if (nostr:is-hex (index-atom $items $at) 64)
       (relay:hex-keys $items (+ $at 1)) false)))

(= (relay:integer-items $items $at)
   (if (>= $at (size-atom $items)) true
     (if (nostr:is-integer (index-atom $items $at))
       (relay:integer-items $items (+ $at 1)) false)))

(= (relay:filter-part $key $value)
   (case (relay:filter-key $key)
     ((ById (relay:key-filter ById $value))
      (ByAuthor (relay:key-filter ByAuthor $value))
      (ByKind (case $value
                (((JsonArray $items) (if (relay:integer-items $items 0) (ByKind $items) BadFilter))
                 ($other BadFilter))))
      (Since (if (nostr:is-integer $value) (Since $value) BadFilter))
      (Until (if (nostr:is-integer $value) (Until $value) BadFilter))
      (Limit (if (nostr:is-integer $value) (Limit $value) BadFilter))
      ($unrecognized
       (if (relay:tag-key $key)
         (case $value
           (((JsonArray $items)
             (if (nostr:all-text $items) (ByTag (str:char-slice $key 1 2) $items) BadFilter))
            ($other BadFilter)))
         BadFilter)))))
(= (relay:key-filter $kind $value)
   (case $value
     (((JsonArray $items) (if (relay:hex-keys $items 0) ($kind $items) BadFilter))
      ($other BadFilter))))

(= (relay:compile-filter $raw)
   (case $raw
     (((JsonObject $fields)
       (case (nostr:field $raw "until_id")
         ((nostr:missing (relay:filter-parts $fields () 5000))
          ($id (let $t (nostr:field $raw "until")
            (if (and (nostr:is-integer $t) (nostr:is-hex $id 64))
              (relay:filter-parts (filter-atom $fields $f
                 (case $f (((JsonPair "until_id" $v) false) ($other true)))) ((After $t $id)) 5000)
              BadFilter))))))
      ($other BadFilter))))
(= (relay:filter-parts $fields $parts $limit)
   (if (== $fields ()) (RelayFilter $parts $limit)
     (case (car-atom $fields)
       (((JsonPair $key $value)
         (case (relay:filter-part $key $value)
           ((BadFilter BadFilter)
            ((Limit $n) (relay:filter-parts (cdr-atom $fields) $parts (min-atom ($n 5000))))
            ($part (relay:filter-parts (cdr-atom $fields) (cons-atom $part $parts) $limit)))))))))

(= (relay:matches-parts $event $parts)
   (if (== $parts ()) true
     (if (relay:matches-part $event (car-atom $parts))
       (relay:matches-parts $event (cdr-atom $parts)) false)))
(= (relay:matches-part $event (ById $ids)) (nostr:member (nostr:field $event "id") $ids))
(= (relay:matches-part $event (ByAuthor $keys)) (nostr:member (nostr:field $event "pubkey") $keys))
(= (relay:matches-part $event (ByKind $kinds)) (nostr:member (nostr:field $event "kind") $kinds))
(= (relay:matches-part $event (Since $time)) (>= (nostr:field $event "created_at") $time))
(= (relay:matches-part $event (Until $time)) (<= (nostr:field $event "created_at") $time))
; Until supplies the inclusive time bound. At that second resume past the ID.
(= (relay:matches-part $event (After $time $id))
   (or (< (nostr:field $event "created_at") $time)
       (> (str:compare (nostr:field $event "id") $id) 0)))
(= (relay:matches-part $event (ByTag $tag $values))
   (relay:intersects (nostr:tag-values $event $tag) $values))

(= (relay:placeholders $values) (str:join "," (map-atom $values $value "?")))
(= (relay:in-list $column $values)
   (RelayPredicate
     (str:join "" ($column " IN (" (relay:placeholders $values) ")")) $values))
(= (relay:predicate (ById $ids)) (relay:in-list "e.id" $ids))
(= (relay:predicate (ByAuthor $keys)) (relay:in-list "e.pubkey" $keys))
(= (relay:predicate (ByKind $kinds)) (relay:in-list "e.kind" $kinds))
(= (relay:predicate (Since $time)) (RelayPredicate "e.created_at >= ?" ($time)))
(= (relay:predicate (Until $time)) (RelayPredicate "e.created_at <= ?" ($time)))
(= (relay:predicate (After $time $id))
   (RelayPredicate "(e.created_at < ? OR e.id > ?)" ($time $id)))
(= (relay:predicate (ByTag $tag $values))
   (RelayPredicate
     (str:join "" ("EXISTS (SELECT 1 FROM tags INDEXED BY tags_id WHERE id=e.id AND k=? AND v IN ("
                   (relay:placeholders $values) "))"))
     (cons-atom $tag $values)))

(= (relay:sql $parts $clauses $values)
   (if (== $parts ()) (RelayPredicate (str:join " AND " $clauses) $values)
     (let (RelayPredicate $clause $params) (relay:predicate (car-atom $parts))
       (relay:sql (cdr-atom $parts) (cons-atom $clause $clauses) (relay:append $params $values)))))

(= (relay:has-ids $parts)
   (if (== $parts ()) false
     (case (car-atom $parts)
       (((ById $ids) true) ($other (relay:has-ids (cdr-atom $parts)))))))

; An exact-ID filter can start at the event primary key. Other filters start
; at the two existing reader indexes. Both apply visibility and filters
; before ordering and limiting rows.
(= (relay:select-history $reader $parts)
   (if (relay:has-ids $parts)
     (let (RelayPredicate $where $values)
       (relay:sql $parts
         ("(e.pubkey=? OR EXISTS (SELECT 1 FROM tags INDEXED BY tags_id WHERE id=e.id AND k='p' AND v=?))")
         ($reader $reader))
       (RelayPredicate (relay:cat ("SELECT e.id,e.json FROM events e WHERE " $where)) $values))
     (let (RelayPredicate $where $values) (relay:sql $parts ("1") ())
       (RelayPredicate
         (relay:cat ("WITH visible(id) AS (SELECT id FROM events WHERE pubkey=? UNION SELECT id FROM tags WHERE k='p' AND v=?) "
                     "SELECT e.id,e.json FROM visible CROSS JOIN events e ON e.id=visible.id WHERE " $where))
         (relay:append ($reader $reader) $values)))))
(= (relay:history $db $reader (RelayFilter $parts $limit))
   (let (RelayPredicate $select $values) (relay:select-history $reader $parts)
     (let* (($sql (relay:cat ($select " ORDER BY e.created_at DESC,e.id LIMIT ?")))
            ($params (relay:append $values ($limit))))
       (case (sqlite:observe $db $sql $params 5000)
         (((sqlite:result $columns $rows $changed $rowid) (RelayRows $rows))
          ($error (RelayStorageError $error)))))))
