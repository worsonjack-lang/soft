using System.Drawing.Drawing2D;
using System.ComponentModel;
using System.Windows.Forms;

namespace CodexLink.Windows;

/// <summary>Small owner-drawn capsule button with keyboard activation and DPI-scaled bounds.</summary>
internal sealed class PillButton : Control
{
    private bool _hover;
    private bool _pressed;
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public bool Primary { get; set; } = true;
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public Color TintStart { get; set; } = Color.FromArgb(103, 245, 230);
    [DesignerSerializationVisibility(DesignerSerializationVisibility.Hidden)]
    public Color TintEnd { get; set; } = Color.FromArgb(36, 185, 230);

    public PillButton()
    {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw |
                 ControlStyles.SupportsTransparentBackColor | ControlStyles.Selectable, true);
        BackColor = Color.Transparent;
        Cursor = Cursors.Hand;
        TabStop = true;
        Font = new Font("Microsoft YaHei UI", 13.5f, FontStyle.Bold, GraphicsUnit.Point);
    }

    public void SetPalette(Color start, Color end)
    {
        TintStart = start;
        TintEnd = end;
        Invalidate();
    }

    protected override void OnEnabledChanged(EventArgs e) { base.OnEnabledChanged(e); Invalidate(); }
    protected override void OnTextChanged(EventArgs e) { base.OnTextChanged(e); Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { _hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hover = false; _pressed = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e)
    {
        if (e.Button == MouseButtons.Left) { _pressed = true; Focus(); Invalidate(); }
        base.OnMouseDown(e);
    }
    protected override void OnMouseUp(MouseEventArgs e) { _pressed = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (Enabled && (e.KeyCode == Keys.Enter || e.KeyCode == Keys.Space))
        {
            e.Handled = true;
            OnClick(EventArgs.Empty);
        }
        base.OnKeyDown(e);
    }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override bool IsInputKey(Keys keyData) => keyData is Keys.Enter or Keys.Space || base.IsInputKey(keyData);

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
        var rect = new RectangleF(1, 1, Width - 2, Height - 2);
        using var path = UiDrawing.Rounded(rect, Math.Min(rect.Height, rect.Width) / 2f);
        byte dim = (byte)(Enabled ? (_pressed ? 150 : _hover ? 240 : 255) : 175);
        if (Primary)
        {
            var c0 = Color.FromArgb(dim, TintStart);
            var c1 = Color.FromArgb(dim, TintEnd);
            using var fill = new LinearGradientBrush(rect, c0, c1, 45f);
            g.FillPath(fill, path);
            using var border = new Pen(Color.FromArgb((byte)(Enabled ? 90 : 45), 255, 255, 255), Math.Max(1f, Width / 300f));
            g.DrawPath(border, path);
            using var textBrush = new SolidBrush(Color.FromArgb(dim, 7, 20, 38));
            DrawLabel(g, textBrush, rect);
        }
        else
        {
            var alpha = Enabled ? (byte)(_pressed ? 36 : _hover ? 42 : 24) : (byte)14;
            using var fill = new SolidBrush(Color.FromArgb(alpha, 255, 255, 255));
            g.FillPath(fill, path);
            using var border = new Pen(Color.FromArgb((byte)(Enabled ? 42 : 24), 255, 255, 255), Math.Max(1f, Width / 240f));
            g.DrawPath(border, path);
            using var textBrush = new SolidBrush(Color.FromArgb((byte)(Enabled ? (_pressed ? 160 : 230) : 110), 255, 255, 255));
            DrawLabel(g, textBrush, rect);
        }
        if (Focused && ShowFocusCues)
        {
            using var focus = new Pen(Color.FromArgb(170, 255, 255, 255), 1.2f) { DashStyle = DashStyle.Dot };
            var inner = RectangleF.Inflate(rect, -4, -4);
            using var innerPath = UiDrawing.Rounded(inner, inner.Height / 2f);
            g.DrawPath(focus, innerPath);
        }
    }

    private void DrawLabel(Graphics g, Brush brush, RectangleF rect)
    {
        using var format = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center, FormatFlags = StringFormatFlags.NoWrap };
        g.DrawString(Text, Font, brush, rect, format);
    }
}
