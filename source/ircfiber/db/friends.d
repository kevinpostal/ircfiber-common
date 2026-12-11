module ircfiber.db.friends;

import std.algorithm.searching : canFind;
import std.uni : isWhite;
import std.utf : UTFException;
import vibe.core.log : logWarn;
import vibe.data.bson : Bson;
import vibe.db.mongo.mongo;
import ircfiber.db.mongo : AppMongoConnection;
import ircfiber.models.network : lastSeenBufferKey;

enum MAX_FRIENDS = 200;

struct FriendRecord {
    string id;
    string userId;
    string networkId;
    string nick;
    string nickKey;
    long createdAt; // Unix milliseconds
    /// Free-text per-friend note, shown under the nick in People.
    string note = "";

    Bson toBson() const @trusted {
        return Bson([
            "_id": Bson(id), "userId": Bson(userId), "networkId": Bson(networkId),
            "nick": Bson(nick), "nickKey": Bson(nickKey), "createdAt": Bson(createdAt),
            "note": Bson(note),
        ]);
    }

    static FriendRecord fromBson(Bson b) @trusted {
        string note = "";
        try {
            if (b["note"].type == Bson.Type.string) note = b["note"].get!string;
        } catch (Exception) {
        }
        return FriendRecord(b["_id"].get!string, b["userId"].get!string,
            b["networkId"].get!string, b["nick"].get!string, b["nickKey"].get!string,
            b["createdAt"].get!long, note);
    }
}

string friendNickKey(string nick) @safe {
    return lastSeenBufferKey(nick);
}

string validateFriendNick(string nick) @safe {
    if (!nick.length) return "empty";
    if (nick.length > 64) return "too_long";
    if ("#&+!:".canFind(nick[0])) return "channel_name";
    try {
        foreach (dchar c; nick) {
            if (c == ',' || c < 0x20 || (c >= 0x7F && c <= 0x9F) || c.isWhite)
                return "bad_char";
        }
    } catch (UTFException) {
        return "bad_char";
    }
    return "";
}

enum MAX_FRIEND_NOTE_BYTES = 2000;

/// Empty clears the note. Single line, no control characters.
string validateFriendNote(string note) @safe {
    if (note.length > MAX_FRIEND_NOTE_BYTES) return "too_long";
    try {
        foreach (dchar c; note) {
            if (c < 0x20) return "bad_char";
        }
    } catch (UTFException) {
        return "bad_char";
    }
    return "";
}
final class FriendRepository {
    private enum collectionName = "friends";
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
            logWarn("Failed to create friends nick index: %s", e.msg);
        }
        try {
            auto keys = Bson.emptyObject;
            keys["userId"] = Bson(1);
            keys["createdAt"] = Bson(1);
            collection.createIndex(keys);
        } catch (Exception e) {
            logWarn("Failed to create friends list index: %s", e.msg);
        }
    }

    FriendRecord[] listByUser(string userId) @trusted {
        FindOptions options;
        options.sort = Bson(["createdAt": Bson(1)]);
        FriendRecord[] friends;
        foreach (doc; collection.find(Bson(["userId": Bson(userId)]), options))
            friends ~= FriendRecord.fromBson(doc);
        return friends;
    }

    long countByUser(string userId) @trusted {
        return collection.countDocuments(Bson(["userId": Bson(userId)]));
    }

    bool insert(FriendRecord r) @trusted {
        auto query = Bson(["userId": Bson(r.userId), "networkId": Bson(r.networkId), "nickKey": Bson(r.nickKey)]);
        if (!collection.findOne(query).isNull) return false;
        try {
            collection.insertOne(r.toBson());
        } catch (Exception e) {
            if (e.msg.canFind("E11000")) return false;
            throw e;
        }
        return true;
    }

    FriendRecord removeById(string userId, string id) @trusted {
        auto command = Bson.emptyObject;
        command["findAndModify"] = Bson(collectionName);
        command["query"] = Bson(["_id": Bson(id), "userId": Bson(userId)]);
        command["remove"] = Bson(true);
        auto doc = AppMongoConnection.getDb().runCommandChecked(command)["value"];
        return doc.isNull ? FriendRecord.init : FriendRecord.fromBson(doc);
    }

    FriendRecord getById(string userId, string id) @trusted {
        auto doc = collection.findOne(Bson(["_id": Bson(id), "userId": Bson(userId)]));
        return doc.isNull ? FriendRecord.init : FriendRecord.fromBson(doc);
    }

    /// Sets the free-text note; returns false when the friend is not yours.
    bool setNote(string userId, string id, string note) @trusted {
        auto result = collection.updateOne(
            Bson(["_id": Bson(id), "userId": Bson(userId)]),
            Bson(["$set": Bson(["note": Bson(note)])]));
        return result.modifiedCount > 0;
    }

    long deleteByNetwork(string userId, string networkId) @trusted {
        return collection.deleteMany(Bson(["userId": Bson(userId), "networkId": Bson(networkId)])).deletedCount;
    }

    long deleteForUser(string userId) @trusted {
        return collection.deleteMany(Bson(["userId": Bson(userId)])).deletedCount;
    }
}

@("FriendRecord round-trips through BSON")
unittest {
    const record = FriendRecord("friend-1", "user-1", "net-1", "Nick[", "nick{", 1_765_000_000_000L);
    assert(FriendRecord.fromBson(record.toBson()) == record);
}

@("FriendRecord round-trips its note, old rows default to empty")
unittest {
    auto noted = FriendRecord("friend-2", "user-1", "net-1", "Nick[", "nick{", 1_765_000_000_000L, "met at FOSDEM");
    assert(FriendRecord.fromBson(noted.toBson()) == noted);
    auto legacy = Bson([
        "_id": Bson("friend-3"), "userId": Bson("user-1"), "networkId": Bson("net-1"),
        "nick": Bson("Oak"), "nickKey": Bson("oak"), "createdAt": Bson(1_765_000_000_000L),
    ]);
    assert(FriendRecord.fromBson(legacy).note == "");
}

@("Friend notes accept one line of text")
unittest {
    assert(validateFriendNote("") == "");
    assert(validateFriendNote("met at FOSDEM, likes lisp") == "");
    assert(validateFriendNote("two\nlines") == "bad_char");
    assert(validateFriendNote("tab\there") == "bad_char");
    char[2001] big;
    big[] = 'x';
    assert(validateFriendNote(big[].idup) == "too_long");
}

@("Friend nicks reject unusable MONITOR targets")
unittest {
    foreach (nick, reason; [
        "oak": "", "": "empty", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": "too_long",
        "a b": "bad_char", "a,b": "bad_char", "a\x01": "bad_char", "a\u00A0b": "bad_char",
        "#chan": "channel_name", ":x": "channel_name",
    ]) {
        assert(validateFriendNick(nick) == reason, nick);
    }
    char[65] longNick;
    longNick[] = 'a';
    assert(validateFriendNick(longNick[].idup) == "too_long");
    assert(friendNickKey("Nick[") == "nick{");
}
