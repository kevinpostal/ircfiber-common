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
    /// Legacy free-text note, kept only so the contacts migration can read
    /// it. Never written by toBson anymore; see ircfiber.db.contacts.
    string note = "";
    /// Verified services account name; "" means unknown.
    string account = "";
    /// Unix milliseconds the friend was last seen online; 0 means unknown.
    long lastOnlineAt = 0;

    Bson toBson() const @trusted {
        return Bson([
            "_id": Bson(id), "userId": Bson(userId), "networkId": Bson(networkId),
            "nick": Bson(nick), "nickKey": Bson(nickKey), "createdAt": Bson(createdAt),
            "account": Bson(account), "lastOnlineAt": Bson(lastOnlineAt),
        ]);
    }

    static FriendRecord fromBson(Bson b) @trusted {
        string note = "";
        string account = "";
        long lastOnlineAt = 0;
        try {
            if (b["note"].type == Bson.Type.string) note = b["note"].get!string;
        } catch (Exception) {
        }
        try {
            if (b["account"].type == Bson.Type.string) account = b["account"].get!string;
        } catch (Exception) {
        }
        try {
            if (b["lastOnlineAt"].type == Bson.Type.long_) lastOnlineAt = b["lastOnlineAt"].get!long;
        } catch (Exception) {
        }
        return FriendRecord(b["_id"].get!string, b["userId"].get!string,
            b["networkId"].get!string, b["nick"].get!string, b["nickKey"].get!string,
            b["createdAt"].get!long, note, account, lastOnlineAt);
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

/// Empty clears the account. At most 64 bytes, no whitespace or control
/// characters.
string validateFriendAccount(string account) @safe {
    if (account.length > 64) return "too_long";
    try {
        foreach (dchar c; account) {
            if (c.isWhite || c < 0x20 || c == 0x7F || (c >= 0x80 && c <= 0x9F))
                return "bad_char";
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

    /// Sets the verified services account; returns false when the friend is not yours.
    bool setAccount(string userId, string id, string account) @trusted {
        auto result = collection.updateOne(
            Bson(["_id": Bson(id), "userId": Bson(userId)]),
            Bson(["$set": Bson(["account": Bson(account)])]));
        return result.modifiedCount > 0;
    }

    /// Advances the last-seen-online stamp, never moving it backwards. Returns
    /// false when the friend is not yours or the stamp did not advance.
    bool advanceLastOnline(string userId, string id, long at) @trusted {
        auto result = collection.updateOne(
            Bson(["_id": Bson(id), "userId": Bson(userId)]),
            Bson(["$max": Bson(["lastOnlineAt": Bson(at)])]));
        return result.modifiedCount > 0;
    }

    /// Clears the legacy free-text note; returns false when the friend is not yours.
    bool clearNote(string userId, string id) @trusted {
        auto result = collection.updateOne(
            Bson(["_id": Bson(id), "userId": Bson(userId)]),
            Bson(["$set": Bson(["note": Bson("")])]));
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

@("FriendRecord round-trips its account and lastOnlineAt, old rows default to empty")
unittest {
    auto stored = FriendRecord("friend-2", "user-1", "net-1", "Nick[", "nick{",
        1_765_000_000_000L, "met at FOSDEM", "Oak", 1_765_000_000_001L);
    const roundTripped = FriendRecord.fromBson(stored.toBson());
    assert(roundTripped.account == "Oak" && roundTripped.lastOnlineAt == 1_765_000_000_001L);
    // The legacy note is readable but never written back.
    assert(stored.note == "met at FOSDEM" && roundTripped.note == "");
    auto legacy = Bson([
        "_id": Bson("friend-3"), "userId": Bson("user-1"), "networkId": Bson("net-1"),
        "nick": Bson("Oak"), "nickKey": Bson("oak"), "createdAt": Bson(1_765_000_000_000L),
    ]);
    const parsed = FriendRecord.fromBson(legacy);
    assert(parsed.note == "" && parsed.account == "" && parsed.lastOnlineAt == 0);
}

@("Friend accounts accept a single token")
unittest {
    assert(validateFriendAccount("") == "");
    assert(validateFriendAccount("Oak") == "");
    assert(validateFriendAccount("oak_123") == "");
    assert(validateFriendAccount("has space") == "bad_char");
    assert(validateFriendAccount("has\ttab") == "bad_char");
    assert(validateFriendAccount("new\nline") == "bad_char");
    assert(validateFriendAccount("del\x7F") == "bad_char");
    char[65] big;
    big[] = 'x';
    assert(validateFriendAccount(big[].idup) == "too_long");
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
