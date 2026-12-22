return {
    class = "TCEForm", name = "Designed",
    { "Left", 300 },
    { "Height", 120 },
    { "Width", 260 },
    { "BorderStyle", name = "bsDialog" },
    { "Caption", "From a designer" },
    { "Menu", name = "MainMenu1" },
    { "OnShow", name = "DesignedShow" },
    {
        class = "TCEPanel", name = "CEPanel1",
        { "Height", 60 },
        { "Align", name = "alTop" },
        {
            class = "TCEButton", name = "CEButton1",
            { "Left", 8 },
            { "Font.Color", name = "clRed" },
            { "Font.Height", -14 },
            { "Anchors", set = { "akTop", "akLeft" } },
            { "Caption", "Press" },
            { "OnClick", name = "DesignedClick" },
        },
        {
            class = "TCEComboBox", name = "CEComboBox1",
            { "ItemIndex", 1 },
            { "Items.Strings", list = { "a", "b", } },
        },
    },
    {
        class = "TCEListView", name = "CEListView1",
        { "Columns", items = {
            {
                { "Caption", "Name" },
                { "Width", 90 },
            },
            {
            },
        } },
        { "Unknown.Thing", 3 },
    },
    {
        class = "TCETimer", name = "Timer1",
        { "Enabled", false },
        { "Interval", 50 },
    },
    {
        class = "TMainMenu", name = "MainMenu1",
        {
            class = "TMenuItem", name = "File1",
            { "Caption", "File" },
            {
                class = "TMenuItem", name = "Open1",
                { "Caption", "Open" },
            },
        },
    },
}
