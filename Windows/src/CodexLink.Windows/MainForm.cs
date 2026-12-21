using System.ComponentModel;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Reflection;
using System.Windows.Forms;
using CodexLink.Core;

namespace CodexLink.Windows;

internal static class UiDrawing
{
    public static GraphicsPath Rounded(RectangleF r, float radius)
    {
        var path = new GraphicsPath();
        if (r.Width <= 0 || r.Height <= 0) return path;
        radius = Math.Min(radius, Math.Min(r.Width, r.Height) / 2f);
        if (radius <= 0.01f) { path.AddRectangle(r); return path; }
        var d = radius * 2f;
        path.AddArc(r.X, r.Y, d, d, 180, 90);
        path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    public static Color WithAlpha(Color c, int alpha) => Color.FromArgb(Math.Clamp(alpha, 0, 255), c.R, c.G, c.B);
}

/// <summary>
/// Dark native WinForms shell reproducing the macOS 540×552 card layout. All chrome is
/// locally painted; there is no WebView, network-loaded asset, telemetry or UI automation.
/// </summary>
public sealed class MainForm : Form
{
    private static readonly Color Mint = Color.FromArgb(103, 245, 230);
    private static readonly Color Aqua = Color.FromArgb(36, 185, 230);
    private static readonly Color Rose = Color.FromArgb(255, 138, 138);
    private static readonly Color Amber = Color.FromArgb(255, 198, 109);
    private const float LogicalWidth = 540f;
    private const float LogicalHeight = 552f;

    private readonly LauncherModel _model;
    private readonly PillButton _primary = new();
    private readonly PillButton _secondary = new() { Primary = false };
    private readonly PillButton _confirmKeep = new() { Primary = false };
    private readonly PillButton _confirmRestart = new() { Primary = true, TintStart = Amber, TintEnd = Color.FromArgb(255, 158, 105) };
    private readonly System.Windows.Forms.Timer _animation = new() { Interval = 110 };
    private Bitmap? _icon;
    private float _scale = 1f;
    private bool _initialized;

    private readonly Font _title = new("Segoe UI", 34f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _subtitle = new("Microsoft YaHei UI", 15.2f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _tinyMint = new("Microsoft YaHei UI", 10.8f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _caption = new("Microsoft YaHei UI", 10.5f, FontStyle.Regular, GraphicsUnit.Point);
    private readonly Font _proxyValue = new("Segoe UI", 15f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _status = new("Microsoft YaHei UI", 10.5f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _headline = new("Microsoft YaHei UI", 17.2f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _detail = new("Microsoft YaHei UI", 12.1f, FontStyle.Regular, GraphicsUnit.Point);
    private readonly Font _confirmTitle = new("Microsoft YaHei UI", 18.2f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _confirmSub = new("Microsoft YaHei UI", 10.7f, FontStyle.Bold, GraphicsUnit.Point);
    private readonly Font _confirmBody = new("Microsoft YaHei UI", 12.1f, FontStyle.Regular, GraphicsUnit.Point);
    private readonly Font _footer = new("Microsoft YaHei UI", 9.9f, FontStyle.Regular, GraphicsUnit.Point);

    public MainForm()
    {
        Text = "Codex Link";
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        MinimizeBox = true;
        StartPosition = FormStartPosition.CenterScreen;
        AutoScaleMode = AutoScaleMode.None;
        BackColor = Color.FromArgb(6, 18, 37);
        DoubleBuffered = true;
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint, true);
        ClientSize = new Size(540, 552);
        try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
        try
        {
            using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("CodexLink.AppIcon.png");
            if (stream is not null)
            {
                using var decoded = new Bitmap(stream);
                _icon = new Bitmap(decoded);
            }
        }
        catch { _icon = null; }
        var driver = new WindowsLauncherDriver(AutoExitFromDriver, _ => { });
        _model = new LauncherModel(driver);
        _model.PropertyChanged += ModelOnPropertyChanged;
        _primary.Click += (_, _) =>
        {
            if (_model.ShowsWakeRecoveryActions) _model.RetryShowWindow();
            else if (_model.Phase == LaunchPhase.Success && !_model.IsWorking) _model.OpenChatGPT();
            else if (!_model.IsWorking) _ = _model.ConnectAsync();
        };
        _secondary.Click += (_, _) =>
        {
            if (_model.ShowsWakeRecoveryActions) _model.ExitDirectly();
            else _model.OpenWeb();
        };
        _confirmKeep.Click += (_, _) => _model.AnswerRestartConfirmation(false);
        _confirmRestart.Click += (_, _) => _model.AnswerRestartConfirmation(true);
        Controls.AddRange(new Control[] { _primary, _secondary, _confirmKeep, _confirmRestart });
        _animation.Tick += (_, _) => { if (_model.IsWorking) InvalidateLogical(new RectangleF(50, 269, 60, 60)); };
        _initialized = true;
        UpdateScale();
        LayoutButtons();
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        UpdateScale();
        LayoutButtons();
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        _ = _model.ConnectAsync();
    }

    protected override void OnDpiChanged(DpiChangedEventArgs e)
    {
        base.OnDpiChanged(e);
        UpdateScale();
        LayoutButtons();
        Invalidate();
    }

    private void UpdateScale()
    {
        try
        {
            _scale = Math.Max(1f, DeviceDpi / 96f);
            if (IsHandleCreated)
            {
                var target = new Size((int)Math.Round(LogicalWidth * _scale), (int)Math.Round(LogicalHeight * _scale));
                if (ClientSize != target) ClientSize = target;
            }
        }
        catch { _scale = 1f; }
    }

    private void InvalidateLogical(RectangleF logical)
    {
        if (!IsHandleCreated || IsDisposed) return;
        Invalidate(new Rectangle(
            (int)Math.Floor(logical.X * _scale) - 2, (int)Math.Floor(logical.Y * _scale) - 2,
            (int)Math.Ceiling(logical.Width * _scale) + 4, (int)Math.Ceiling(logical.Height * _scale) + 4));
    }

    private void AutoExitFromDriver()
    {
        if (IsDisposed || Disposing) return;
        if (InvokeRequired)
        {
            try { BeginInvoke(new Action(Close)); } catch { }
        }
        else Close();
    }

    private void ModelOnPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!_initialized || IsDisposed || Disposing) return;
        if (InvokeRequired) { try { BeginInvoke(new Action(RefreshUi)); } catch { } }
        else RefreshUi();
    }

    private void RefreshUi()
    {
        if (IsDisposed) return;
        _animation.Enabled = _model.IsWorking;
        LayoutButtons();
        Invalidate();
    }

    private Rectangle Scaled(float x, float y, float w, float h) =>
        new((int)Math.Round(x * _scale), (int)Math.Round(y * _scale), (int)Math.Round(w * _scale), (int)Math.Round(h * _scale));

    private void LayoutButtons()
    {
        if (!_initialized) return;
        var confirmation = _model.ShowRestartConfirmation;
        _primary.Visible = !confirmation;
        _secondary.Visible = !confirmation;
        _confirmKeep.Visible = confirmation;
        _confirmRestart.Visible = confirmation;
        _confirmKeep.Text = "保留当前会话";
        _confirmRestart.Text = "确认重启";
        _confirmKeep.Bounds = Scaled(67, 378, 214, 46);
        _confirmRestart.Bounds = Scaled(292, 378, 182, 46);
        _primary.Bounds = Scaled(34, 449, 312, 48);
        _secondary.Bounds = Scaled(358, 449, 148, 48);
        if (_model.ShowsWakeRecoveryActions)
        {
            _primary.Text = _model.ManualActionInProgress ? "正在处理…" : "重新显示窗口";
            _secondary.Text = "直接退出";
            _primary.Enabled = !_model.ManualActionInProgress && !_model.IsWorking;
            _secondary.Enabled = !_model.ManualActionInProgress && !_model.IsWorking;
        }
        else
        {
            _primary.Text = _model.IsWorking ? "正在连接…" : _model.Phase == LaunchPhase.Success ? "返回 ChatGPT" : "重新连接";
            _secondary.Text = "打开网页版";
            _primary.Enabled = !_model.IsWorking;
            _secondary.Enabled = !_model.IsWorking;
        }
        if (_primary.Primary) _primary.SetPalette(Mint, Aqua);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        var g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
        var sx = ClientSize.Width / LogicalWidth;
        var sy = ClientSize.Height / LogicalHeight;
        g.ScaleTransform(sx, sy);
        PaintBackdrop(g);
        PaintHeader(g);
        PaintProxyCard(g);
        PaintStatusCard(g);
        PaintFooter(g);
        if (_model.ShowRestartConfirmation) PaintConfirmation(g);
    }

    private static void PaintBackdrop(Graphics g)
    {
        var rect = new RectangleF(0, 0, LogicalWidth, LogicalHeight);
        using (var bg = new LinearGradientBrush(new PointF(0, 0), new PointF(LogicalWidth, LogicalHeight), Color.FromArgb(6, 18, 37), Color.FromArgb(10, 50, 66)))
        {
            bg.InterpolationColors = new ColorBlend
            {
                Colors = new[] { Color.FromArgb(6, 18, 37), Color.FromArgb(10, 32, 56), Color.FromArgb(10, 50, 66) },
                Positions = new[] { 0f, 0.52f, 1f },
            };
            g.FillRectangle(bg, rect);
        }
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (var glow1 = new SolidBrush(Color.FromArgb(22, 34, 211, 238))) g.FillEllipse(glow1, -120, -119, 350, 350);
        using (var glow2 = new SolidBrush(Color.FromArgb(15, 91, 108, 255))) g.FillEllipse(glow2, 350, 341, 290, 290);
    }

    private void PaintHeader(Graphics g)
    {
        if (_icon is not null)
        {
            using var shadow = new SolidBrush(Color.FromArgb(44, 0, 0, 0));
            using var shadowPath = UiDrawing.Rounded(new RectangleF(37, 45, 99, 99), 24);
            g.FillPath(shadow, shadowPath);
            g.DrawImage(_icon, new RectangleF(34, 38, 102, 102));
        }
        else
        {
            using var fallback = new SolidBrush(Mint);
            g.FillEllipse(fallback, 44, 48, 82, 82);
        }
        var titleRect = new RectangleF(157, 42, 330, 58);
        using (var titleBrush = new LinearGradientBrush(titleRect, Color.White, Color.FromArgb(189, 247, 242), 35f))
        using (var format = new StringFormat(StringFormatFlags.NoWrap) { LineAlignment = StringAlignment.Center })
            g.DrawString("Codex Link", _title, titleBrush, titleRect, format);
        using (var soft = new SolidBrush(Color.FromArgb(184, 255, 255, 255)))
            g.DrawString("桌面连接助手", _subtitle, soft, 158, 96);
        using (var dot = new SolidBrush(Mint)) g.FillEllipse(dot, 158, 130, 6, 6);
        using (var tag = new SolidBrush(Color.FromArgb(235, Mint)))
            g.DrawString("自动识别当前系统代理", _tinyMint, tag, 170, 122);
        using (var platform = new SolidBrush(Color.FromArgb(118, 255, 255, 255)))
        {
            var fmt = new StringFormat { Alignment = StringAlignment.Far };
            g.DrawString("WINDOWS · x64", _caption, platform, new RectangleF(350, 54, 156, 22), fmt);
        }
    }

    private static string StatusText(LauncherModel m)
    {
        if (m.ShowRestartConfirmation) return "待确认";
        return m.Phase switch
        {
            LaunchPhase.Failure => "需要处理",
            LaunchPhase.Cancelled => "已取消",
            LaunchPhase.Working => "处理中",
            _ => "参数就绪",
        };
    }

    private static Color Indicator(LauncherModel m)
    {
        if (m.ShowRestartConfirmation) return Amber;
        return m.Phase switch
        {
            LaunchPhase.Failure => Rose,
            LaunchPhase.Cancelled => Amber,
            LaunchPhase.Working => Aqua,
            _ => Mint,
        };
    }

    private void PaintProxyCard(Graphics g)
    {
        var card = new RectangleF(34, 164, 472, 74);
        using (var path = UiDrawing.Rounded(card, 20))
        using (var fill = new SolidBrush(Color.FromArgb(17, 255, 255, 255)))
        using (var border = new Pen(Color.FromArgb(27, 255, 255, 255), 1f))
        {
            g.FillPath(fill, path);
            g.DrawPath(border, path);
        }
        using (var iconBg = UiDrawing.Rounded(new RectangleF(52, 178, 46, 46), 12))
        using (var bg = new SolidBrush(Color.FromArgb(31, Mint)))
            g.FillPath(bg, iconBg);
        using (var pen = new Pen(Mint, 2.2f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
        {
            // Tiny stylised network glyph drawn locally; no icon font dependency.
            g.DrawEllipse(pen, 66, 191, 18, 18);
            g.DrawLine(pen, 66, 200, 84, 200);
            g.DrawArc(pen, 71, 191, 8, 18, 90, 180);
            g.DrawLine(pen, 60, 207, 92, 207);
        }
        using (var caption = new SolidBrush(Color.FromArgb(133, 255, 255, 255)))
            g.DrawString("当前系统代理", _caption, caption, 113, 178);
        var label = _model.ProxyLabel;
        float size = 15f;
        Font valueFont = _proxyValue;
        Font? fitted = null;
        using var valueRect = new StringFormat { FormatFlags = StringFormatFlags.NoWrap, Trimming = StringTrimming.EllipsisCharacter };
        while (g.MeasureString(label, valueFont).Width > 268 && size > 10.5f)
        {
            size -= 0.5f;
            fitted?.Dispose();
            fitted = new Font("Segoe UI", size, FontStyle.Bold, GraphicsUnit.Point);
            valueFont = fitted;
        }
        using (var valueBrush = new SolidBrush(Color.FromArgb(240, 255, 255, 255)))
            g.DrawString(label, valueFont, valueBrush, new RectangleF(113, 197, 270, 28), valueRect);
        fitted?.Dispose();

        var accent = Indicator(_model);
        using (var dot = new SolidBrush(accent)) g.FillEllipse(dot, 429, 180, 7, 7);
        using (var status = new SolidBrush(Color.FromArgb(168, 255, 255, 255)))
            g.DrawString(StatusText(_model), _status, status, 442, 175);
    }

    private void PaintStatusCard(Graphics g)
    {
        var card = new RectangleF(34, 253, 472, 184);
        var accent = Indicator(_model);
        using (var path = UiDrawing.Rounded(card, 22))
        using (var fill = new SolidBrush(Color.FromArgb(14, 255, 255, 255)))
        using (var border = new Pen(Color.FromArgb(_model.Phase == LaunchPhase.Failure ? 72 : 50, accent), 1.05f))
        {
            g.FillPath(fill, path);
            g.DrawPath(border, path);
        }
        var cx = 80f; var cy = 300f; var radius = 25f;
        using (var halo = new SolidBrush(Color.FromArgb(34, accent))) g.FillEllipse(halo, cx - radius, cy - radius, radius * 2, radius * 2);
        using (var ring = new Pen(Color.FromArgb(88, accent), 1.1f)) g.DrawEllipse(ring, cx - radius, cy - radius, radius * 2, radius * 2);
        if (_model.IsWorking) PaintSpinner(g, cx, cy, accent);
        else if (_model.Phase == LaunchPhase.Success) PaintCheck(g, cx, cy, accent);
        else if (_model.Phase == LaunchPhase.Cancelled) PaintPause(g, cx, cy, accent);
        else PaintBang(g, cx, cy, accent);

        using var formats = new StringFormat { Trimming = StringTrimming.None, FormatFlags = StringFormatFlags.LineLimit };
        using (var titleBrush = new SolidBrush(Color.FromArgb(246, 255, 255, 255)))
            g.DrawString(_model.Headline, _headline, titleBrush, new RectangleF(120, 272, 362, 34), formats);
        PaintDetailFitted(g, _model.Detail, new RectangleF(120, 307, 362, 98), accent);
        PaintProgress(g, new RectangleF(54, 417, 432, 5), _model.Progress, accent);
    }

    private void PaintDetailFitted(Graphics g, string text, RectangleF bounds, Color accent)
    {
        using var format = new StringFormat { Trimming = StringTrimming.None, FormatFlags = StringFormatFlags.LineLimit };
        for (var size = 12.1f; size >= 8.8f; size -= 0.4f)
        {
            using var font = Math.Abs(size - 12.1f) < 0.01f ? new Font(_detail.FontFamily, size, FontStyle.Regular, GraphicsUnit.Point) : new Font("Microsoft YaHei UI", size, FontStyle.Regular, GraphicsUnit.Point);
            var measured = g.MeasureString(text, font, new SizeF(bounds.Width, 1000), format);
            if (measured.Height > bounds.Height && size > 8.9f) continue;
            using var brush = new SolidBrush(Color.FromArgb(186, 255, 255, 255));
            g.DrawString(text, font, brush, bounds, format);
            return;
        }
    }

    private static void PaintSpinner(Graphics g, float cx, float cy, Color accent)
    {
        var angle = (float)(Environment.TickCount64 % 1000) * 0.36f;
        using var pen = new Pen(accent, 3.1f) { StartCap = LineCap.Round, EndCap = LineCap.Round };
        g.DrawArc(pen, cx - 9, cy - 9, 18, 18, angle, 250f);
    }

    private static void PaintCheck(Graphics g, float cx, float cy, Color accent)
    {
        using var pen = new Pen(accent, 3.4f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
        g.DrawLines(pen, new[] { new PointF(cx - 10, cy), new PointF(cx - 3, cy + 7), new PointF(cx + 11, cy - 8) });
    }

    private static void PaintBang(Graphics g, float cx, float cy, Color accent)
    {
        using var pen = new Pen(accent, 3.5f) { StartCap = LineCap.Round, EndCap = LineCap.Round };
        g.DrawLine(pen, cx, cy - 11, cx, cy + 3);
        using var dot = new SolidBrush(accent);
        g.FillEllipse(dot, cx - 2.2f, cy + 8, 4.4f, 4.4f);
    }

    private static void PaintPause(Graphics g, float cx, float cy, Color accent)
    {
        using var brush = new SolidBrush(accent);
        g.FillRectangle(brush, cx - 8, cy - 10, 5.5f, 20);
        g.FillRectangle(brush, cx + 2.5f, cy - 10, 5.5f, 20);
    }

    private static void PaintProgress(Graphics g, RectangleF rect, double progress, Color accent)
    {
        using var bgPath = UiDrawing.Rounded(rect, rect.Height / 2f);
        using (var bg = new SolidBrush(Color.FromArgb(20, 255, 255, 255))) g.FillPath(bg, bgPath);
        var fraction = Math.Clamp(progress, 0, 1);
        var width = Math.Max(7, (float)(rect.Width * fraction));
        var fillRect = new RectangleF(rect.X, rect.Y, width, rect.Height);
        using var fillPath = UiDrawing.Rounded(fillRect, rect.Height / 2f);
        using var gradient = new LinearGradientBrush(fillRect, UiDrawing.WithAlpha(accent, 190), accent, 0f);
        g.FillPath(gradient, fillPath);
    }

    private void PaintFooter(Graphics g)
    {
        using var brush = new SolidBrush(Color.FromArgb(92, 255, 255, 255));
        using var fmt = new StringFormat { Alignment = StringAlignment.Center };
        g.DrawString("仅在本机启动 ChatGPT · 不保存账号或代理密码", _footer, brush, new RectangleF(34, 511, 472, 22), fmt);
    }

    private void PaintConfirmation(Graphics g)
    {
        using (var dim = new SolidBrush(Color.FromArgb(150, 0, 0, 0))) g.FillRectangle(dim, 0, 0, LogicalWidth, LogicalHeight);
        var card = new RectangleF(43, 138, 454, 310);
        using var shadow = new SolidBrush(Color.FromArgb(95, 0, 0, 0));
        using (var sp = UiDrawing.Rounded(new RectangleF(card.X + 4, card.Y + 10, card.Width - 8, card.Height), 26)) g.FillPath(shadow, sp);
        using (var path = UiDrawing.Rounded(card, 26))
        using (var fill = new LinearGradientBrush(card, Color.FromArgb(18, 42, 60), Color.FromArgb(11, 28, 47), 45f))
        using (var border = new Pen(Color.FromArgb(77, Amber), 1.1f))
        {
            g.FillPath(fill, path);
            g.DrawPath(border, path);
        }
        var cx = 92f; var cy = 188f;
        using (var halo = new SolidBrush(Color.FromArgb(36, Amber))) g.FillEllipse(halo, cx - 26, cy - 26, 52, 52);
        using (var ring = new Pen(Color.FromArgb(92, Amber), 1.1f)) g.DrawEllipse(ring, cx - 26, cy - 26, 52, 52);
        using (var pen = new Pen(Amber, 3f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
        {
            g.DrawArc(pen, cx - 10, cy - 10, 20, 20, -55, 280);
            using var arrow = new SolidBrush(Amber);
            g.FillPolygon(arrow, new[] { new PointF(cx + 11, cy - 9), new PointF(cx + 13, cy + 2), new PointF(cx + 4, cy - 2) });
        }
        using (var white = new SolidBrush(Color.White)) g.DrawString("要重启 ChatGPT 吗？", _confirmTitle, white, 132, 163);
        using (var amberBrush = new SolidBrush(Color.FromArgb(242, Amber))) g.DrawString("当前会话尚未被打断", _confirmSub, amberBrush, 133, 194);
        using (var body = new SolidBrush(Color.FromArgb(198, 255, 255, 255)))
        using (var fmt = new StringFormat { Trimming = StringTrimming.None })
        {
            var bodyRect = new RectangleF(card.X + 24, 224, card.Width - 48, 138);
            g.DrawString(_model.ConfirmationMessage, _confirmBody, body, bodyRect, fmt);
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _model.PropertyChanged -= ModelOnPropertyChanged;
            _animation.Dispose();
            _icon?.Dispose();
            foreach (var f in new[] { _title, _subtitle, _tinyMint, _caption, _proxyValue, _status, _headline, _detail, _confirmTitle, _confirmSub, _confirmBody, _footer }) f.Dispose();
            _primary.Font.Dispose();
            _secondary.Font?.Dispose();
            _confirmKeep.Font?.Dispose();
            _confirmRestart.Font?.Dispose();
        }
        base.Dispose(disposing);
    }
}
