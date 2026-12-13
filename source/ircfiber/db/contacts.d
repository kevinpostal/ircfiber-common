module ircfiber.db.contacts;

import std.algorithm : sort;
import std.algorithm.searching : canFind;
import std.datetime.systime : Clock;
import std.uni : isWhite;
import std.utf : UTFException;
import std.uuid : randomUUID;
import vibe.core.log : logWarn;
import vibe.data.bson : Bson;
import vibe.data.json : Json;
import vibe.db.mongo.mongo;
import ircfiber.db.friends : friendNickKey;
import ircfiber.db.mongo : AppMongoConnection;

enum MAX_CONTACT_NOTE_BYTES = 2000;

/// Empty clears the note. Single line, no control characters.
string validateContactNote(string note) @safe {
    if (note.length > MAX_CONTACT_NOTE_BYTES) return "too_long";
    try {
        foreach (dchar c; note) {
            if (c < 0x20) return "bad_char";
        }
    } catch (UTFException) {
        return "bad_char";
    }
    return "";
}

/// One nick a user has conversed with on one network. Records that share a
/// `personId` are the same person (linked nicks); the record whose
/// `id == personId` is the root and carries the person's note.
struct ContactRecord {
    string id;
    string userId;
    string networkId;
    string nick;
    string nickKey;
    string personId;
    string note = "";
    long updatedAt; // Unix milliseconds

    Bson toBson() const @trusted {
        return Bson([
            "_id": Bson(id), "userId": Bson(userId), "networkId": Bson(networkId),
            "nick": Bson(nick), "nickKey": Bson(nickKey), "personId": Bson(personId),
            "note": Bson(note), "updatedAt": Bson(updatedAt),
        ]);
    }

    static ContactRecord fromBson(Bson b) @trusted {
        string personId;
        string note = "";
        long updatedAt = 0;
        try {
            if (b["personId"].type == Bson.Type.string) personId = b["personId"].get!string;
        } catch (Exception) {
        }
        try {
            if (b["note"].type == Bson.Type.string) note = b["note"].get!string;
        } catch (Exception) {
        }
        try {
            if (b["updatedAt"].type == Bson.Type.long_) updatedAt = b["updatedAt"].get!long;
        } catch (Exception) {
        }
        const id = b["_id"].get!string;
        if (!personId.length) personId = id;
        return ContactRecord(id, b["userId"].get!string,
            b["networkId"].get!string, b["nick"].get!string, b["nickKey"].get!string,
            personId, note, updatedAt);
    }

    Json toJson() const {
        return Json([
            "networkId": Json(networkId), "nick": Json(nick),
            "personId": Json(personId), "note": Json(note),
            "updatedAt": Json(updatedAt),
        ]);
    }
}

private long nowMs() @trusted {
    return Clock.currTime.toUnixTime!long * 1000;
}

private string truncateUtf8(string s, size_t maxBytes) @safe pure {
    if (s.length <= maxBytes) return s;
    size_t cut = maxBytes;
    while (cut > 0 && (s[cut] & 0xC0) == 0x80) cut--;
    return s[0 .. cut];
}

final class ContactRepository {
    private enum collectionName = "contacts";
    private MongoCollection collection;

    this() {
        collection = AppMongoConnection.getDb()[collectionName];
        ensureIndexes();
    }

    private void ensureIndexes() @trusted {
        try {
            IndexOptions options;
            options.unique = true;
            auto keys = Bson.emptyObject;
            keys["userId"] = Bson(1);
            keys["networkId"] = Bson(1);
            keys["nickKey"] = Bson(1);
            collection.createIndex(keys, options);
        } catch (Exception e) {
            logWarn("Failed to create contacts nick index: %s", e.msg);
        }
        try {
            auto keys = Bson.emptyObject;
            keys["userId"] = Bson(1);
            keys["personId"] = Bson(1);
            collection.createIndex(keys);
        } catch (Exception e) {
            logWarn("Failed to create contacts person index: %s", e.msg);
        }
    }

    ContactRecord[] listByUser(string userId) @trusted {
        FindOptions options;
        options.sort = Bson(["updatedAt": Bson(1)]);
        ContactRecord[] contacts;
        foreach (doc; collection.find(Bson(["userId": Bson(userId)]), options))
            contacts ~= ContactRecord.fromBson(doc);
        return contacts;
    }

    ContactRecord getById(string userId, string id) @trusted {
        auto doc = collection.findOne(Bson(["_id": Bson(id), "userId": Bson(userId)]));
        return doc.isNull ? ContactRecord.init : ContactRecord.fromBson(doc);
    }

    ContactRecord[] listByPerson(string userId, string personId) @trusted {
        ContactRecord[] contacts;
        foreach (doc; collection.find(Bson(["userId": Bson(userId), "personId": Bson(personId)])))
            contacts ~= ContactRecord.fromBson(doc);
        return contacts;
    }

    /// Returns the existing record, inserting a fresh root (personId == id)
    /// when missing. A duplicate-key race re-reads the winner's row.
    ContactRecord ensure(string userId, string networkId, string nick) @trusted {
        auto existing = collection.findOne(
            Bson(["userId": Bson(userId), "networkId": Bson(networkId), "nickKey": Bson(friendNickKey(nick))]));
        if (!existing.isNull) return ContactRecord.fromBson(existing);
        auto record = ContactRecord(randomUUID().toString(), userId, networkId,
            nick, friendNickKey(nick), "", "", nowMs());
        record.personId = record.id;
        try {
            collection.insertOne(record.toBson());
        } catch (Exception e) {
            if (!e.msg.canFind("E11000")) throw e;
            auto winner = collection.findOne(
                Bson(["userId": Bson(userId), "networkId": Bson(networkId), "nickKey": Bson(record.nickKey)]));
            if (!winner.isNull) return ContactRecord.fromBson(winner);
            throw e;
        }
        return record;
    }

    /// Writes the note to the record's root (id == personId) and returns it.
    ContactRecord setNote(string userId, string networkId, string nick, string note) @trusted {
        auto record = ensure(userId, networkId, nick);
        collection.updateOne(Bson(["_id": Bson(record.personId), "userId": Bson(userId)]),
            Bson(["$set": Bson(["note": Bson(note), "updatedAt": Bson(nowMs())])]));
        return getById(userId, record.personId);
    }

    /// Merges b's person into a's person and returns every record now in it.
    /// When both roots carry different non-empty notes they are joined with
    /// " · " (truncated to MAX_CONTACT_NOTE_BYTES on a UTF-8 boundary) on
    /// a's root and cleared on b's root.
    ContactRecord[] link(string userId, string aNet, string aNick, string bNet, string bNick) @trusted {
        auto a = ensure(userId, aNet, aNick);
        auto b = ensure(userId, bNet, bNick);
        if (a.personId == b.personId) return listByPerson(userId, a.personId);
        auto aRoot = getById(userId, a.personId);
        auto bRoot = getById(userId, b.personId);
        const now = nowMs();
        collection.updateMany(Bson(["userId": Bson(userId), "personId": Bson(b.personId)]),
            Bson(["$set": Bson(["personId": Bson(a.personId), "updatedAt": Bson(now)])]));
        if (aRoot.id.length && bRoot.id.length && aRoot.note.length
                && bRoot.note.length && aRoot.note != bRoot.note) {
            const merged = truncateUtf8(aRoot.note ~ " · " ~ bRoot.note, MAX_CONTACT_NOTE_BYTES);
            collection.updateOne(Bson(["_id": Bson(aRoot.id), "userId": Bson(userId)]),
                Bson(["$set": Bson(["note": Bson(merged), "updatedAt": Bson(now)])]));
            collection.updateOne(Bson(["_id": Bson(bRoot.id), "userId": Bson(userId)]),
                Bson(["$set": Bson(["note": Bson(""), "updatedAt": Bson(now)])]));
        } else if (bRoot.id.length && bRoot.note.length && aRoot.id.length && aRoot.note == bRoot.note) {
            collection.updateOne(Bson(["_id": Bson(bRoot.id), "userId": Bson(userId)]),
                Bson(["$set": Bson(["note": Bson(""), "updatedAt": Bson(now)])]));
        }
        return listByPerson(userId, a.personId);
    }

    /// Detaches one record into its own person and returns it. When the
    /// record was the root of others, the earliest-updated remaining member
    /// becomes the new root and takes over the note.
    ContactRecord unlink(string userId, string networkId, string nick) @trusted {
        auto record = ensure(userId, networkId, nick);
        const now = nowMs();
        if (record.personId != record.id) {
            collection.updateOne(Bson(["_id": Bson(record.id), "userId": Bson(userId)]),
                Bson(["$set": Bson(["personId": Bson(record.id), "updatedAt": Bson(now)])]));
            return getById(userId, record.id);
        }
        auto rest = listByPerson(userId, record.id);
        ContactRecord[] others;
        foreach (ref m; rest)
            if (m.id != record.id) others ~= m;
        if (!others.length) return record;
        others.sort!((x, y) => x.updatedAt < y.updatedAt || (x.updatedAt == y.updatedAt && x.id < y.id));
        const newRootId = others[0].id;
        foreach (ref m; others)
            collection.updateOne(Bson(["_id": Bson(m.id), "userId": Bson(userId)]),
                Bson(["$set": Bson(["personId": Bson(newRootId), "updatedAt": Bson(now)])]));
        if (record.note.length)
            collection.updateOne(Bson(["_id": Bson(newRootId), "userId": Bson(userId)]),
                Bson(["$set": Bson(["note": Bson(record.note), "updatedAt": Bson(now)])]));
        collection.updateOne(Bson(["_id": Bson(record.id), "userId": Bson(userId)]),
            Bson(["$set": Bson(["note": Bson(""), "updatedAt": Bson(now)])]));
        return getById(userId, record.id);
    }

    void deleteByNetwork(string networkId) @trusted {
        collection.deleteMany(Bson(["networkId": Bson(networkId)]));
    }

    void deleteForUser(string userId) @trusted {
        collection.deleteMany(Bson(["userId": Bson(userId)]));
    }
}

@("ContactRecord round-trips through BSON, missing personId defaults to id")
unittest {
    const record = ContactRecord("contact-1", "user-1", "net-1", "Nick[", "nick{",
        "contact-1", "met at FOSDEM", 1_765_000_000_000L);
    assert(ContactRecord.fromBson(record.toBson()) == record);
    auto legacy = Bson([
        "_id": Bson("contact-2"), "userId": Bson("user-1"), "networkId": Bson("net-1"),
        "nick": Bson("Oak"), "nickKey": Bson("oak"),
    ]);
    const parsed = ContactRecord.fromBson(legacy);
    assert(parsed.personId == "contact-2" && parsed.note == "" && parsed.updatedAt == 0);
}

@("Contact notes accept one line of text")
unittest {
    assert(validateContactNote("") == "");
    assert(validateContactNote("met at FOSDEM, likes lisp") == "");
    assert(validateContactNote("two\nlines") == "bad_char");
    assert(validateContactNote("tab\there") == "bad_char");
    char[2001] big;
    big[] = 'x';
    assert(validateContactNote(big[].idup) == "too_long");
}

@("Contact note merge truncates on a UTF-8 boundary")
unittest {
    char[1999] big;
    big[] = 'x';
    const merged = truncateUtf8(big[].idup ~ " · é", MAX_CONTACT_NOTE_BYTES);
    assert(merged.length <= MAX_CONTACT_NOTE_BYTES);
    import std.utf : validate;
    validate(merged);
}
