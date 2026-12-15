#define SCRIPT_NAME    "NX_FireButtons"
#define SCRIPT_VERSION "v0.2.1"
#include "nexus_header"

// ROOT. Firepit HUD button renderer. Pure label renderer: LOAD an atlas, then SHOW a label on a prim/face.
// The firepit PAGE controller (to build) decides WHICH label each button shows according to the fire state
// (cold/lit, basket picked/not) and calls SHOW. No craft state-machine here (unlike the P1 NX_Playback_Buttons).
//
// Atlas `atlas-P1-FireButton` : PNG transparent 1024 x 512, grille 2 x 2 (cellules 512 x 256).
//   cadre 0 = LIT    (haut gauche)      cadre 1 = RELOAD (haut droite)
//   cadre 2 = KILL   (bas  gauche)      cadre 3 = DISCARD(bas  droite)
//   lecture gauche->droite puis haut->bas, zéro-based. UV repeats <0.5,0.5>, centre par cellule.
//
// 918340 LOAD: exact texture inventory name, or empty for DEFAULT_ATLAS.
// 918341 SHOW: JSON [primName, face, label] or [primName, face, label, active]; label LIT/RELOAD/KILL/DISCARD,
//              active 0 = greyed/inactive (default 1).
// 918343 STATUS: READY/LOADED/SHOWN:label/UNLOADED/ERROR:reason. Replies echo request id.
integer LOAD = 918340;
integer SHOW = 918341;
integer STATUS = 918343;
string DEFAULT_ATLAS = "atlas-P1-FireButton";
string FIRE_PRIM  = "P1_ACTION1";      // lit/reload button (diagnostic only; SHOW addresses prims by name)
string CLEAR_PRIM = "P1_ACTION2";      // kill/discard button
integer BUTTON_FACE = 1;
integer DIAGNOSTIC_CHANNEL = 918344;   // Owner chat: /918344 firebuttons (read-only).
string gAtlas;
string gLastError;

reply(string text, key ticket)
{
    if (llSubStringIndex(text, "ERROR:") == 0 && text != gLastError)
    {
        llOwnerSay("[Fire buttons] " + text);
        gLastError = text;
    }
    llMessageLinked(LINK_THIS, STATUS, text, ticket);
}

integer findPrim(string name)
{
    name = llToLower(llStringTrim(name, STRING_TRIM));
    if (name == "") return 0;
    integer found;
    integer i;
    for (i = 1; i <= llGetNumberOfPrims(); ++i)
    {
        if (llToLower(llStringTrim(llGetLinkName(i), STRING_TRIM)) == name)
        {
            if (found) return 0;
            found = i;
        }
    }
    return found;
}

integer frameFor(string label)
{
    if (label == "LIT")     return 0;
    if (label == "RELOAD")  return 1;
    if (label == "KILL")    return 2;
    if (label == "DISCARD") return 3;
    return -1;
}

integer validFace(integer link, integer face)
{
    if (link < 1 || face < 0) return FALSE;
    return face < llGetLinkNumberOfSides(link);
}

string defaultAtlas()
{
    if (llGetInventoryType(DEFAULT_ATLAS) == INVENTORY_TEXTURE) return DEFAULT_ATLAS;
    if (llGetInventoryType("atlas-P1-FireButton.png") == INVENTORY_TEXTURE) return "atlas-P1-FireButton.png";
    return "";
}

string surfaceError(string name, integer link, integer face)
{
    if (!link) return "ERROR:Missing or duplicate button prim: " + name;
    if (!validFace(link, face)) return "ERROR:" + name + " face " + (string)face
        + " is invalid; prim has " + (string)llGetLinkNumberOfSides(link) + " faces";
    return "";
}

inspectButton(string name, integer face)
{
    integer link = findPrim(name);
    string error = surfaceError(name, link, face);
    if (error != "") { llOwnerSay("[Fire buttons] " + error); return; }
    list texture = llGetLinkPrimitiveParams(link, [PRIM_TEXTURE, face]);
    llOwnerSay("[Fire buttons] " + name + " link=" + (string)link + " face=" + (string)face
        + " texture=" + llList2String(texture, 0) + " repeats=" + llList2String(texture, 1)
        + " offset=" + llList2String(texture, 2));
}

diagnose()
{
    string available = defaultAtlas();
    if (available == "") available = "MISSING";
    llOwnerSay("[Fire buttons] Script running; active atlas=" + gAtlas + "; available atlas=" + available);
    inspectButton(FIRE_PRIM, BUTTON_FACE);
    inspectButton(CLEAR_PRIM, BUTTON_FACE);
}

// 2 x 2 grid sampler: cell center via UV repeats <0.5,0.5>. col = frame%2, row = frame/2.
showFrame(integer link, integer face, integer frame, integer active)
{
    float u = -0.25 + (float)(frame % 2) * 0.5;
    float v = 0.25 - (float)(frame / 2) * 0.5;
    vector col = <1.0, 1.0, 1.0>;
    if (!active) col = <0.4, 0.4, 0.4>;              // greyed = inactive
    llSetLinkTextureAnim(link, 0, face, 1, 1, 0.0, 0.0, 0.0);
    llSetLinkPrimitiveParamsFast(link, [
        PRIM_TEXTURE, face, gAtlas, <0.5, 0.5, 0.0>, <u, v, 0.0>, 0.0,
        PRIM_COLOR, face, col, 1.0,
        PRIM_FULLBRIGHT, face, TRUE
    ]);
}

showButton(string payload, key ticket)
{
    if (llJsonValueType(payload, []) != JSON_ARRAY)
    { reply("ERROR:SHOW expects [primName, face, label]", ticket); return; }
    list args = llJson2List(payload);
    integer n = llGetListLength(args);
    if ((n != 3 && n != 4)
        || llJsonValueType(payload, [0]) != JSON_STRING
        || llJsonValueType(payload, [1]) != JSON_NUMBER
        || llJsonValueType(payload, [2]) != JSON_STRING)
    { reply("ERROR:SHOW expects [primName, face, label] or [primName, face, label, active]", ticket); return; }
    float faceValue = (float)llList2String(args, 1);
    integer face = (integer)faceValue;
    if (faceValue != (float)face)
    { reply("ERROR:Face must be an integer", ticket); return; }
    integer active = TRUE;
    if (n == 4)
    {
        if (llJsonValueType(payload, [3]) != JSON_NUMBER)
        { reply("ERROR:active must be 0 or 1", ticket); return; }
        active = (integer)llList2String(args, 3) != 0;
    }
    string label = llToUpper(llStringTrim(llList2String(args, 2), STRING_TRIM));
    integer frame = frameFor(label);
    integer link = findPrim(llList2String(args, 0));
    if (frame < 0)
    { reply("ERROR:Unknown button label (LIT/RELOAD/KILL/DISCARD)", ticket); return; }
    if (!validFace(link, face))
    { reply("ERROR:Missing or duplicate prim, or invalid face", ticket); return; }
    showFrame(link, face, frame, active);
    reply("SHOWN:" + label, ticket);
}

default
{
    state_entry()
    {
        nexusBoot();
        llListen(DIAGNOSTIC_CHANNEL, "", llGetOwner(), "");
        reply("READY", NULL_KEY);
    }

    link_message(integer sender, integer number, string text, key ticket)
    {
        if (number == NEXUS_MEM_REPORT) { nexusMemReport(); return; }
        if (sender != llGetLinkNumber()) return;
        if (number == LOAD)
        {
            if (text == "")
            {
                text = defaultAtlas();
                if (text == "")
                { reply("ERROR:Missing button atlas in ROOT inventory (atlas-P1-FireButton[.png])", ticket); return; }
            }
            if (llGetInventoryType(text) != INVENTORY_TEXTURE)
            { reply("ERROR:Texture missing from ROOT inventory: " + text, ticket); return; }
            gAtlas = text; // Failed LOAD leaves the previous atlas active.
            reply("LOADED", ticket);
            return;
        }
        if (number != SHOW) return;
        if (gAtlas == "" || llGetInventoryType(gAtlas) != INVENTORY_TEXTURE)
        { reply("ERROR:LOAD an inventory texture before SHOW", ticket); return; }
        showButton(text, ticket);
    }

    listen(integer channel, string name, key source, string text)
    {
        if (channel == DIAGNOSTIC_CHANNEL && source == llGetOwner()
            && llToLower(llStringTrim(text, STRING_TRIM)) == "firebuttons") diagnose();
    }

    changed(integer change)
    {
        if (change & (CHANGED_OWNER | CHANGED_LINK)) { llResetScript(); return; }
        if ((change & CHANGED_INVENTORY) && gAtlas != "")
        {
            if (llGetInventoryType(gAtlas) != INVENTORY_TEXTURE)
            {
                gAtlas = "";
                reply("UNLOADED", NULL_KEY);
            }
        }
    }

    on_rez(integer parameter) { llResetScript(); }
}
