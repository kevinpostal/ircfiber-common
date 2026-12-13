module ircfiber.redis.fiber_nicks;

import std.string : indexOf, strip;
import std.uni : toLower;
import ircfiber.db.friends : friendNickKey;
import ircfiber.storage.redis : RedisStorage;

/// Canonicalizes an IRC server host for the Fiber-nick index: trimmed,
/// lower-cased, with a single trailing root dot dropped.
string fiberHostKey(string host) @safe {
    auto key = host.strip.toLower;
    if (key.length && key[$ - 1] == '.') key = key[0 .. $ - 1];
    return key;
}

/// Redis key for "nick is currently an IRC Fiber user here".
private string fiberNickKey(string host, string nick) @safe {
    return "irc:fibernick:" ~ fiberHostKey(host) ~ ":" ~ friendNickKey(nick);
}

/// Marks a nick as belonging to an IRC Fiber user for 90 seconds.
/// Callers refresh on a shorter cadence (30 s) so entries never flap.
void publishFiberNick(RedisStorage redis, string host, string nick, string userId, string networkId) @trusted {
    redis.getDb().setEX(fiberNickKey(host, nick), 90, userId ~ " " ~ networkId);
}

/// Resolves a nick to the Fiber user holding it right now. Returns false
/// when the entry is missing, expired or malformed.
bool lookupFiberNick(RedisStorage redis, string host, string nick,
        out string userId, out string networkId) @trusted {
    userId = "";
    networkId = "";
    string value;
    try value = redis.getDb().get!string(fiberNickKey(host, nick));
    catch (Exception) return false;
    if (!value.length) return false;
    const sep = value.indexOf(' ');
    if (sep == size_t.max || sep == 0 || sep + 1 >= value.length) return false;
    userId = value[0 .. sep];
    networkId = value[sep + 1 .. $];
    return userId.length > 0 && networkId.length > 0;
}

@("fiberHostKey strips, folds case and drops one trailing dot")
unittest {
    assert(fiberHostKey("  IRC.Example.COM. ") == "irc.example.com");
    assert(fiberHostKey("irc.example.com") == "irc.example.com");
    assert(fiberHostKey("") == "");
}

@("fiber nick entries round-trip user and network ids")
unittest {
    import ircfiber.testing.isolated_db : isolatedTestRedis;
    auto redis = isolatedTestRedis("FiberNicks.publish");
    if (redis is null) return;
    const key = "irc:fibernick:irc.example.test:oak";
    scope (exit) {
        try redis.getDb().del(key);
        catch (Exception) {}
    }
    string userId, networkId;
    assert(!lookupFiberNick(redis, "irc.example.test", "Oak", userId, networkId));
    publishFiberNick(redis, "IRC.Example.Test.", "OAK", "user-1", "net-1");
    assert(lookupFiberNick(redis, "irc.example.test", "oak", userId, networkId));
    assert(userId == "user-1" && networkId == "net-1");
    // A host-only mask entry never resolves by nick.
    assert(!lookupFiberNick(redis, "other.example.test", "oak", userId, networkId));
}
