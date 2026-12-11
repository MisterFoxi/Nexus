#define SCRIPT_NAME    "NX_Render_Selected"
#define SCRIPT_VERSION "v0.1.3"
#include "nexus_header"

// Shared rendering implementation. Install in ROOT beside FURWARE.
// One instance per panel: PANEL = "NEARBY" or "SELECTED".
// Selected uses the same development face layout as Nearby; settings stay explicit.
string PANEL = "SELECTED";
integer VIEW = 918290;
integer RENDER_READY = 918291;
integer SET_GENRE = 918319;      // <- NX_HudFace: active genre changed -> re-derive the per-page atlas names
integer FACE = 1;
key DEFAULT_ICON = "f1076325-9b08-d475-fd4c-346e4e93f33d";
// Atlas names are derived from the active genre + this panel's page: "<genre>_P<n>_<role>".
// Empty genre (not yet provisioned) falls back to the legacy hard-coded names for back-compat.
string gGenre;
string gAtTitres;
string gAtActions;
string gAtQuant;
string gTable;
integer gPageLink;
list gUnits;
list gIcons;
// View: current page, total pages, then 4 x [name, quantity, icon, occupied].
list gView;

// REVIEW: duplicate normalized names select the first match; detect ambiguity to avoid writing to the wrong prim.
integer findLink(string name)
{
    integer i;
    for (i = 1; i <= llGetNumberOfPrims(); ++i)
        if (llToLower(llStringTrim(llGetLinkName(i), STRING_TRIM)) == llToLower(name)) return i;
    return 0;
}

// Log assembly mistakes during setup; validFace guards the actual writes.
integer checkedLink(string name, integer face)
{
    integer link = findLink(name);
    if (!link) llOwnerSay("[Render " + PANEL + "] Missing prim: " + name);
    else if (face < 0 || face >= llGetLinkNumberOfSides(link))
        llOwnerSay("[Render " + PANEL + "] Configure face for " + name);
    return link;
}

// A genre-specific atlas overrides the generic one only when it actually exists
// in inventory; otherwise the generic atlas is kept (most textures are shared).
string pickAtlas(string genred, string generic)
{
    if (llGetInventoryType(genred) == INVENTORY_TEXTURE) return genred;
    if (llGetInventoryType(genred + ".png") == INVENTORY_TEXTURE) return genred + ".png";
    return generic;
}

// Derive the three per-role atlas names from genre + this panel's page.
// Genre unset (not yet provisioned) -> generic names directly.
deriveAtlases()
{
    string pg = "P0";
    if (PANEL == "P3_NEAR" || PANEL == "P3_SEL") pg = "P2";
    if (gGenre == "")
    {
        gAtTitres = "atlas-hud-titres-v2";
        gAtActions = "atlas-hud-actions-v2";
        gAtQuant = "atlas-quantites-fleches-v2";
        return;
    }
    gAtTitres = pickAtlas(gGenre + "_" + pg + "_titres", "atlas-hud-titres-v2");
    gAtActions = pickAtlas(gGenre + "_" + pg + "_actions", "atlas-hud-actions-v2");
    gAtQuant = pickAtlas(gGenre + "_" + pg + "_quantites", "atlas-quantites-fleches-v2");
}

configure()
{
    deriveAtlases();
    string quantity = "P0_QTY_";
    string icon = "P0_Icon_";
    gTable = "P0_Table1";
    if (PANEL == "SELECTED")
    {
        gTable = "P0_Table2";
        quantity = "P0_SEL_QTY_";
        icon = "P0_SEL_ICON_";
    }
    else if (PANEL == "P3_NEAR")
    {
        gTable = "P3_Table1";
        quantity = "P3_QTY_";
        icon = "P3_Icon_";
    }
    else if (PANEL == "P3_SEL")
    {
        gTable = "P3_Table2";
        quantity = "P3_Sel_QTY_";
        icon = "P3_Sel_Icon_";
    }
    gPageLink = 0;
    if (PANEL == "NEARBY") gPageLink = checkedLink("P0_PAGE", FACE);
    else if (PANEL == "SELECTED") gPageLink = checkedLink("P0_SEL_PAGE", FACE);
    gUnits = []; gIcons = [];
    integer i;
    for (i = 0; i < 4; ++i)
    {
        gUnits += [findLink(quantity + (string)i)];
        gIcons += [findLink(icon + (string)i)];
    }
}

integer validFace(integer link, integer face)
{
    if (!link || face < 0) return FALSE;
    return face < llGetLinkNumberOfSides(link);
}

hide(integer link, integer face)
{
    if (validFace(link, face)) llSetLinkAlpha(link, 0.0, face);
}

integer atlasCell(integer link, string atlas, integer frame, integer columns, integer rows)
{
    if (!validFace(link, FACE)) return FALSE;
    if (llGetInventoryType(atlas) != INVENTORY_TEXTURE) atlas += ".png";
    if (llGetInventoryType(atlas) != INVENTORY_TEXTURE) return FALSE;
    float width = 1.0 / (float)columns;
    float height = 1.0 / (float)rows;
    float u = -0.5 + ((float)(frame % columns) + 0.5) * width;
    float v = 0.5 - ((float)(frame / columns) + 0.5) * height;
    llSetLinkPrimitiveParamsFast(link, [
        PRIM_TEXTURE, FACE, atlas, <width, height, 0.0>, <u, v, 0.0>, 0.0,
        PRIM_COLOR, FACE, <1.0, 1.0, 1.0>, 1.0]);
    return TRUE;
}

// Flatten control characters and fit the existing 24-character FURWARE row.
string displayName(string name)
{
    name = llDumpList2String(llParseStringKeepNulls(name,
        [llUnescapeURL("%0A"), llUnescapeURL("%0D"), llUnescapeURL("%09")], []), " ");
    if (llStringLength(name) > 24) return llGetSubString(name, 0, 20) + "...";
    while (llStringLength(name) < 24) name += " ";
    return name;
}

render()
{
    // Static controls are available before the first scan/view and after inventory changes.
    if (PANEL == "NEARBY")
    {
        atlasCell(findLink("P0_TITLE"), gAtTitres, 0, 2, 2);
        atlasCell(findLink("P0_ACTION1"), gAtActions, 0, 2, 2);
        atlasCell(findLink("P0_ACTION2"), gAtActions, 1, 2, 2);
    }
    if (llGetListLength(gView) != 18) return;
    list lines;
    integer row;
    for (row = 0; row < 4; ++row)
    {
        integer offset = 2 + row * 4;
        integer units = llList2Integer(gUnits, row);
        integer iconLink = llList2Integer(gIcons, row);
        integer occupied = llList2Integer(gView, offset + 3);
        integer quantity = llList2Integer(gView, offset + 1);
        string name = "";
        if (occupied) name = llList2String(gView, offset);
        integer quantityShown;
        if (occupied && quantity >= 1 && quantity <= 10)
            quantityShown = atlasCell(units, gAtQuant, quantity - 1, 4, 4);
        if (!quantityShown)
        {
            hide(units, FACE);
            if (occupied && quantity > 0)
            {
                string suffix = " " + (string)quantity;
                name = llGetSubString(name, 0, 23 - llStringLength(suffix)) + suffix;
            }
        }
        lines += [displayName(name)];
        if (!occupied) hide(iconLink, FACE);
        else if (validFace(iconLink, FACE))
        {
            key icon = (key)llStringTrim(llList2String(gView, offset + 2), STRING_TRIM);
            integer hasIcon = FALSE;
            if (icon) hasIcon = TRUE;
            if (hasIcon || !atlasCell(iconLink, gAtQuant, 12, 4, 4))
            {
                if (!hasIcon) icon = DEFAULT_ICON;
                llSetLinkPrimitiveParamsFast(iconLink, [
                    PRIM_TEXTURE, FACE, icon, <1.0, 1.0, 0.0>, ZERO_VECTOR, 0.0,
                    PRIM_COLOR, FACE, <1.0, 1.0, 1.0>, 1.0]);
            }
        }
    }
    // The vertical recipient-selection table has one physical row.
    if (PANEL == "P3_SEL") lines = llList2List(lines, 0, 0);
    llMessageLinked(LINK_SET, 0, "a=left;w=none;tags=off", (key)("fw_conf:" + gTable));
    llMessageLinked(LINK_SET, 0, llDumpList2String(lines, "\n"), (key)("fw_data:" + gTable));
    if (PANEL == "NEARBY" || PANEL == "SELECTED")
    {
        integer page = llList2Integer(gView, 0);
        if (page < 1 || page > 10 || !atlasCell(gPageLink, gAtQuant, page - 1, 4, 4))
            hide(gPageLink, FACE);
        string prefix = "P0_";
        if (PANEL == "SELECTED") prefix = "P0_SEL_";
        atlasCell(findLink(prefix + "PREV"), gAtQuant, 10, 4, 4);
        atlasCell(findLink(prefix + "NEXT"), gAtQuant, 11, 4, 4);
    }
    else if (PANEL == "P3_NEAR")
    {
        atlasCell(findLink("P2_TITLE"), gAtTitres, 2, 2, 2);
        atlasCell(findLink("P2_ACTION1"), gAtActions, 0, 2, 2);
        atlasCell(findLink("P2_ACTION2"), gAtActions, 3, 2, 2);
    }
}

default
{
    state_entry()
    { nexusBoot();
        if (PANEL != "NEARBY" && PANEL != "SELECTED" && PANEL != "P3_NEAR" && PANEL != "P3_SEL")
        { llOwnerSay("[Render] Invalid PANEL setting."); return; }
        gGenre = llLinksetDataRead("hud:genre");   // "" before provisioning -> legacy atlas names
        configure();
        gView = [1, 1, "", 0, "", 0, "", 0, "", 0, "", 0, "", 0, "", 0, "", 0];   // boot: clear the panel (empty 18-field view) instead of leaving stale prims
        render();
        llMessageLinked(LINK_THIS, RENDER_READY, PANEL, NULL_KEY);
    }
    on_rez(integer parameter) { llResetScript(); }
    changed(integer change)
    {
        if (change & CHANGED_LINK) configure();
        if (change & (CHANGED_LINK | CHANGED_INVENTORY)) render();
    }
    link_message(integer sender, integer number, string payload, key panel)
    {
        if (number == NEXUS_MEM_REPORT) { nexusMemReport(); return; }
        if (number == SET_GENRE)
        {
            if (sender != llGetLinkNumber()) return;   // root-local push from NX_HudFace
            gGenre = payload;
            deriveAtlases();
            render();
            return;
        }
        if ((string)panel == "fw_ready") { render(); return; }
        if (sender != llGetLinkNumber() || number != VIEW || (string)panel != PANEL) return;
        // REVIEW: decoding has no field-length budget; same-root producers must bound the view payload.
        list view = llParseStringKeepNulls(payload, ["|"], []);
        if (llGetListLength(view) != 18) return;
        if (llList2Integer(view, 0) < 1 || llList2Integer(view, 1) < llList2Integer(view, 0)) return;
        integer i;
        for (i = 0; i < 18; ++i)
            view = llListReplaceList(view, [llUnescapeURL(llList2String(view, i))], i, i);
        gView = view;
        render();
    }
}
