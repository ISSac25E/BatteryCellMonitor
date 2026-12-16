<#
.SYNOPSIS
    Battery Cell Monitor v3 - Multi-Threaded Serial Backend & Interactive Live Graph Server
.DESCRIPTION
    Zero-dependency (no Python, no Excel, no internet, no Admin required) desktop app:
    - Launches in an isolated, extension-free Edge/Chrome app window (zero AdBlock/extension popups)
    - Supports v1, v2, and v3 firmware seamlessly (auto-detects A6->A1 reversed order on v3)
    - Prevents Windows sleep whenever connected so both 1-min bursts and overnight runs stay uninterrupted
    - Exports standalone interactive HTML reports with dynamic hover inspection & session statistics
    - Optional overnight CSV auto-save and CSV snapshot/open tucked cleanly under More menu
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Web.Extensions

$csharpCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Ports;
using System.Management;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace BatteryCellMonitorV3
{
    public static class PowerHelper
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
        public static extern uint SetThreadExecutionState(uint esFlags);
        public const uint ES_CONTINUOUS = 0x80000000;
        public const uint ES_SYSTEM_REQUIRED = 0x00000001;

        public static void PreventSleep(bool prevent)
        {
            try
            {
                SetThreadExecutionState(prevent ? (ES_CONTINUOUS | ES_SYSTEM_REQUIRED) : ES_CONTINUOUS);
            }
            catch { }
        }
    }

    public class SamplePoint
    {
        public int Id;
        public double ElapsedSec;
        public string WallTime;
        public double[] Cells = new double[6];
        public double[] Taps = new double[6];

        public object[] ToCompactArray()
        {
            return new object[] {
                Id,
                Math.Round(ElapsedSec, 4),
                WallTime,
                Math.Round(Cells[0], 4), Math.Round(Cells[1], 4), Math.Round(Cells[2], 4),
                Math.Round(Cells[3], 4), Math.Round(Cells[4], 4), Math.Round(Cells[5], 4),
                Math.Round(Taps[0], 4),  Math.Round(Taps[1], 4),  Math.Round(Taps[2], 4),
                Math.Round(Taps[3], 4),  Math.Round(Taps[4], 4),  Math.Round(Taps[5], 4)
            };
        }
    }

    public class CalInfo
    {
        public int slot = -1;
        public long seq = 0;
        public int mask = 0;
        public double[] slopes = new double[] { 0.0032258, 0.0032258, 0.0032258, 0.0032258, 0.0032258, 0.0032258 };
        public double[] offsets = new double[] { 0, 0, 0, 0, 0, 0 };
    }

    public class Engine
    {
        private readonly object _sync = new object();
        private readonly object _cmdSync = new object();
        private readonly List<SamplePoint> _samples = new List<SamplePoint>(4096);
        private readonly Queue<string> _cmdResponses = new Queue<string>();

        private SerialPort _sp = null;
        private string _readBuf = "";
        private Thread _serialThread = null;
        private volatile bool _running = true;

        public volatile bool Connected = false;
        public volatile bool WantConnection = false;
        public volatile bool IsLogging = false;
        public volatile bool InWizard = false;
        public volatile bool ShutdownRequested = false;

        public string TargetPort = "";
        public string FwVersion = "";
        public volatile bool IsLegacyV1Fw = false;
        public volatile bool ReversedOrder = false;
        public string CsvPath = "";
        public string StatusMessage = "Ready. Select a COM port and click Connect.";
        public int SampleIntervalMs = 100;
        public int LoggedCount = 0;
        public int ResetGeneration = 1;

        public CalInfo ActiveCal = new CalInfo();
        public double[] LastRawAdc = new double[6];
        public double[] LastRawVolts = new double[6];

        private Stopwatch _elapsedSw = new Stopwatch();
        private double _elapsedOffsetSec = 0.0;
        private DateTime _lastDataUtc = DateTime.UtcNow;
        private DateTime _lastPortCheckUtc = DateTime.MinValue;
        private DateTime _lastReconnectUtc = DateTime.MinValue;
        public DateTime LastClientPollUtc = DateTime.UtcNow;
        public bool ClientHasConnected = false;

        private readonly string _uiHtmlPath;

        public Engine(string uiHtmlPath, string defaultCsvPath)
        {
            _uiHtmlPath = uiHtmlPath;
            CsvPath = defaultCsvPath;
            _serialThread = new Thread(SerialWorkerLoop) { IsBackground = true, Name = "SerialWorker" };
            _serialThread.Start();
        }

        public void Stop()
        {
            _running = false;
            PowerHelper.PreventSleep(false);
            ClosePortInternal();
        }

        private void ClosePortInternal()
        {
            lock (_sync)
            {
                if (_sp != null)
                {
                    try { if (_sp.IsOpen) _sp.Close(); } catch { }
                    try { _sp.Dispose(); } catch { }
                    _sp = null;
                }
                Connected = false;
            }
        }

        public bool Connect(string portName, int intervalMs, out string err)
        {
            err = "";
            ClosePortInternal();
            lock (_sync)
            {
                TargetPort = portName;
                SampleIntervalMs = Math.Max(25, intervalMs);
                WantConnection = true;
                try
                {
                    var sp = new SerialPort(portName, 115200, Parity.None, 8, StopBits.One)
                    {
                        ReadTimeout = 400,
                        WriteTimeout = 400,
                        DtrEnable = true,
                        NewLine = "\n"
                    };
                    sp.Open();
                    _sp = sp;
                    _readBuf = "";
                    Connected = true;
                    _lastDataUtc = DateTime.UtcNow;
                    if (!_elapsedSw.IsRunning) _elapsedSw.Start();
                    StatusMessage = "Connected to " + portName;
                    PowerHelper.PreventSleep(true);
                    return true;
                }
                catch (Exception ex)
                {
                    _sp = null;
                    Connected = false;
                    WantConnection = false;
                    err = ex.Message;
                    StatusMessage = "Failed to open " + portName + ": " + ex.Message;
                    return false;
                }
            }
        }

        public void Disconnect()
        {
            lock (_sync)
            {
                WantConnection = false;
                IsLogging = false;
                PowerHelper.PreventSleep(false);
            }
            ClosePortInternal();
            StatusMessage = "Disconnected.";
        }

        public void ClearGraph()
        {
            lock (_sync)
            {
                _samples.Clear();
                _elapsedOffsetSec = 0.0;
                _elapsedSw.Restart();
                ResetGeneration++;
            }
        }

        public bool StartLogging(string csvPath, string port, int intervalMs, bool resetTimer, out string finalPath, out string err)
        {
            err = "";
            finalPath = string.IsNullOrWhiteSpace(csvPath) ? CsvPath : csvPath.Trim();
            if (string.IsNullOrWhiteSpace(finalPath))
            {
                finalPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "battery_log_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".csv");
            }
            CsvPath = finalPath;

            if (!Connected)
            {
                if (string.IsNullOrWhiteSpace(port))
                {
                    err = "No Arduino COM port selected.";
                    return false;
                }
                if (!Connect(port, intervalMs, out err)) return false;
            }
            else
            {
                int minAllowed = IsLegacyV1Fw ? 100 : 25;
                SampleIntervalMs = Math.Max(minAllowed, intervalMs);
                SendRawLine("INTERVAL " + SampleIntervalMs);
            }

            lock (_sync)
            {
                if (resetTimer)
                {
                    _samples.Clear();
                    _elapsedOffsetSec = 0.0;
                    _elapsedSw.Restart();
                    ResetGeneration++;
                }
                LoggedCount = 0;
                IsLogging = true;
            }
            PowerHelper.PreventSleep(true);
            return true;
        }

        public void StopLogging()
        {
            lock (_sync)
            {
                IsLogging = false;
            }
            if (!Connected) PowerHelper.PreventSleep(false);
            StatusMessage = "Overnight CSV auto-save stopped. Saved to " + Path.GetFileName(CsvPath);
        }

        public void SendRawLine(string line)
        {
            lock (_sync)
            {
                if (_sp != null && _sp.IsOpen)
                {
                    try { _sp.WriteLine(line); } catch { }
                }
            }
        }

        public string SendCommandAndWait(string cmd, string expectedPrefix, int timeoutMs)
        {
            lock (_cmdSync)
            {
                _cmdResponses.Clear();
            }
            SendRawLine(cmd);
            var sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < timeoutMs)
            {
                lock (_cmdSync)
                {
                    while (_cmdResponses.Count > 0)
                    {
                        string resp = _cmdResponses.Dequeue();
                        if (resp.StartsWith(expectedPrefix) || resp.StartsWith("#CAL_ERR") || resp.StartsWith("#ERR"))
                            return resp;
                    }
                }
                if (!Connected) return null;
                Thread.Sleep(15);
            }
            return null;
        }

        private void SerialWorkerLoop()
        {
            while (_running)
            {
                try
                {
                    SerialPort spLocal;
                    bool wantConn;
                    string targetPort;
                    lock (_sync)
                    {
                        spLocal = _sp;
                        wantConn = WantConnection;
                        targetPort = TargetPort;
                    }

                    if (spLocal != null)
                    {
                        if ((DateTime.UtcNow - _lastPortCheckUtc).TotalMilliseconds >= 400)
                        {
                            _lastPortCheckUtc = DateTime.UtcNow;
                            string[] ports = SerialPort.GetPortNames();
                            bool stillExists = Array.IndexOf(ports, targetPort) >= 0;
                            if (!spLocal.IsOpen || !stillExists)
                            {
                                HandleDrop("USB port disappeared");
                                continue;
                            }
                        }

                        try
                        {
                            int avail = spLocal.BytesToRead;
                            if (avail > 0)
                            {
                                string chunk = spLocal.ReadExisting();
                                _readBuf += chunk;
                                int nl;
                                while ((nl = _readBuf.IndexOf('\n')) >= 0)
                                {
                                    string line = _readBuf.Substring(0, nl).Trim('\r', ' ', '\t');
                                    _readBuf = _readBuf.Substring(nl + 1);
                                    if (line.Length > 0) ProcessIncomingLine(line);
                                }
                            }
                            else
                            {
                                if (!InWizard)
                                {
                                    double limitSec = Math.Max(4.0, (SampleIntervalMs / 1000.0) + 3.5);
                                    if ((DateTime.UtcNow - _lastDataUtc).TotalSeconds > limitSec)
                                    {
                                        spLocal.WriteLine("GETCAL");
                                        _lastDataUtc = DateTime.UtcNow;
                                    }
                                }
                            }
                        }
                        catch (Exception ex)
                        {
                            HandleDrop(ex.Message);
                        }
                        Thread.Sleep(12);
                    }
                    else if (wantConn && !string.IsNullOrEmpty(targetPort))
                    {
                        if ((DateTime.UtcNow - _lastReconnectUtc).TotalSeconds >= 1.5)
                        {
                            _lastReconnectUtc = DateTime.UtcNow;
                            string[] ports = SerialPort.GetPortNames();
                            if (Array.IndexOf(ports, targetPort) >= 0)
                            {
                                Thread.Sleep(350);
                                string dummy;
                                if (ReconnectInternal(targetPort, out dummy))
                                {
                                    StatusMessage = "Reconnected to " + targetPort;
                                }
                            }
                        }
                        Thread.Sleep(100);
                    }
                    else
                    {
                        Thread.Sleep(80);
                    }
                }
                catch
                {
                    Thread.Sleep(100);
                }
            }
        }

        private bool ReconnectInternal(string portName, out string err)
        {
            err = "";
            lock (_sync)
            {
                try
                {
                    var sp = new SerialPort(portName, 115200, Parity.None, 8, StopBits.One)
                    {
                        ReadTimeout = 400,
                        WriteTimeout = 400,
                        DtrEnable = true,
                        NewLine = "\n"
                    };
                    sp.Open();
                    _sp = sp;
                    _readBuf = "";
                    Connected = true;
                    _lastDataUtc = DateTime.UtcNow;
                    return true;
                }
                catch (Exception ex)
                {
                    err = ex.Message;
                    return false;
                }
            }
        }

        private void HandleDrop(string reason)
        {
            ClosePortInternal();
            StatusMessage = "DISCONNECTED from " + TargetPort + " (" + reason + "). Waiting to auto-reconnect...";
        }

        private void ProcessIncomingLine(string line)
        {
            int hashIdx = line.IndexOf('#');
            if (hashIdx >= 0)
            {
                line = line.Substring(hashIdx);
                _lastDataUtc = DateTime.UtcNow;

                if (line.StartsWith("#READY,"))
                {
                    if (line.Contains("BatteryCellMonitor_v3"))
                    {
                        IsLegacyV1Fw = false;
                        FwVersion = "v3.0";
                        ReversedOrder = line.Contains("ORDER=A6_TO_A1");
                    }
                    else if (line.Contains("BatteryCellMonitor_v2"))
                    {
                        IsLegacyV1Fw = false;
                        FwVersion = "v2.0";
                        ReversedOrder = false;
                    }
                    else
                    {
                        IsLegacyV1Fw = true;
                        FwVersion = "v1.0";
                        ReversedOrder = false;
                    }
                    int effectiveMs = IsLegacyV1Fw ? Math.Max(100, SampleIntervalMs) : Math.Max(25, SampleIntervalMs);
                    SendRawLine("GETCAL");
                    SendRawLine("INTERVAL " + effectiveMs);
                }
                else if (line.StartsWith("#CAL_INFO,"))
                {
                    ParseCalInfo(line);
                }
                else if (line.StartsWith("#RAW,"))
                {
                    ParseRawLine(line);
                }

                lock (_cmdSync)
                {
                    if (_cmdResponses.Count > 50) _cmdResponses.Dequeue();
                    _cmdResponses.Enqueue(line);
                }
                return;
            }

            string[] parts = line.Split(',');
            if (parts.Length != 12) return;

            double[] v = new double[12];
            for (int i = 0; i < 12; i++)
            {
                if (!double.TryParse(parts[i].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out v[i]))
                    return;
            }

            DateTime nowLocal = DateTime.Now;
            _lastDataUtc = DateTime.UtcNow;
            string wallStr = nowLocal.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture);

            SamplePoint pt;
            bool shouldLog;
            string logFile;
            lock (_sync)
            {
                if (!_elapsedSw.IsRunning) _elapsedSw.Start();
                double elapsed = _elapsedOffsetSec + _elapsedSw.Elapsed.TotalSeconds;
                int nextId = _samples.Count > 0 ? (_samples[_samples.Count - 1].Id + 1) : 0;

                pt = new SamplePoint { Id = nextId, ElapsedSec = elapsed, WallTime = wallStr };
                for (int i = 0; i < 6; i++)
                {
                    pt.Cells[i] = v[i];
                    pt.Taps[i] = v[i + 6];
                }
                _samples.Add(pt);
                shouldLog = IsLogging;
                logFile = CsvPath;
            }

            if (shouldLog && !string.IsNullOrWhiteSpace(logFile))
            {
                try
                {
                    string dir = Path.GetDirectoryName(logFile);
                    if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                    bool needHeader = !File.Exists(logFile) || new FileInfo(logFile).Length == 0;
                    var sb = new StringBuilder(180);
                    if (needHeader)
                    {
                        sb.AppendLine("Elapsed_s,Timestamp,Cell1_V,Cell2_V,Cell3_V,Cell4_V,Cell5_V,Cell6_V,A1_V,A2_V,A3_V,A4_V,A5_V,A6_V");
                    }
                    sb.Append(pt.ElapsedSec.ToString("F3", CultureInfo.InvariantCulture)).Append(',');
                    sb.Append(wallStr);
                    for (int i = 0; i < 6; i++) sb.Append(',').Append(pt.Cells[i].ToString("F4", CultureInfo.InvariantCulture));
                    for (int i = 0; i < 6; i++) sb.Append(',').Append(pt.Taps[i].ToString("F4", CultureInfo.InvariantCulture));
                    sb.AppendLine();
                    File.AppendAllText(logFile, sb.ToString(), Encoding.UTF8);
                    Interlocked.Increment(ref LoggedCount);
                }
                catch (Exception ex)
                {
                    StatusMessage = "CSV Write Error: " + ex.Message;
                }
            }
        }

        private void ParseCalInfo(string line)
        {
            string[] parts = line.Split(',');
            if (parts.Length < 16) return;
            var ci = new CalInfo();
            for (int k = 1; k <= 3; k++)
            {
                string[] kv = parts[k].Split('=');
                if (kv.Length == 2)
                {
                    if (kv[0] == "slot") int.TryParse(kv[1], out ci.slot);
                    else if (kv[0] == "seq") long.TryParse(kv[1], out ci.seq);
                    else if (kv[0] == "mask") int.TryParse(kv[1], out ci.mask);
                }
            }
            for (int i = 0; i < 6; i++)
            {
                double.TryParse(parts[4 + i * 2], NumberStyles.Float, CultureInfo.InvariantCulture, out ci.slopes[i]);
                double.TryParse(parts[5 + i * 2], NumberStyles.Float, CultureInfo.InvariantCulture, out ci.offsets[i]);
            }
            lock (_sync) { ActiveCal = ci; }
        }

        private void ParseRawLine(string line)
        {
            string[] parts = line.Split(',');
            if (parts.Length < 13) return;
            lock (_sync)
            {
                for (int i = 0; i < 6; i++)
                {
                    double.TryParse(parts[1 + i], NumberStyles.Float, CultureInfo.InvariantCulture, out LastRawAdc[i]);
                    double.TryParse(parts[7 + i], NumberStyles.Float, CultureInfo.InvariantCulture, out LastRawVolts[i]);
                }
            }
        }

        public Dictionary<string, object> LoadCsvIntoViewer(string path)
        {
            var res = new Dictionary<string, object>();
            if (!File.Exists(path)) { res["ok"] = false; res["error"] = "File not found."; return res; }
            string[] lines = File.ReadAllLines(path);
            if (lines.Length < 2) { res["ok"] = false; res["error"] = "CSV file has fewer than 2 lines."; return res; }

            string[] headers = lines[0].Split(',');
            int idxElapsed = Array.FindIndex(headers, h => h.Trim().Equals("Elapsed_s", StringComparison.OrdinalIgnoreCase));
            int idxTime    = Array.FindIndex(headers, h => h.Trim().Equals("Timestamp", StringComparison.OrdinalIgnoreCase));
            int idxCell1   = Array.FindIndex(headers, h => h.Trim().Equals("Cell1_V", StringComparison.OrdinalIgnoreCase));
            int idxA1      = Array.FindIndex(headers, h => h.Trim().Equals("A1_V", StringComparison.OrdinalIgnoreCase));
            if (idxCell1 < 0) { res["ok"] = false; res["error"] = "Unrecognized CSV format (missing Cell1_V column)."; return res; }

            var loaded = new List<SamplePoint>(lines.Length);
            DateTime? firstDt = null;
            for (int r = 1; r < lines.Length; r++)
            {
                if (string.IsNullOrWhiteSpace(lines[r])) continue;
                string[] cols = lines[r].Split(',');
                if (cols.Length < idxCell1 + 6) continue;

                string ts = (idxTime >= 0 && idxTime < cols.Length) ? cols[idxTime].Trim() : "";
                double elapsed = 0;
                bool hasElapsed = false;
                if (idxElapsed >= 0 && idxElapsed < cols.Length)
                {
                    hasElapsed = double.TryParse(cols[idxElapsed].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out elapsed);
                }
                if (!hasElapsed)
                {
                    DateTime parsedDt;
                    if (DateTime.TryParse(ts, CultureInfo.InvariantCulture, DateTimeStyles.None, out parsedDt))
                    {
                        if (!firstDt.HasValue) firstDt = parsedDt;
                        elapsed = (parsedDt - firstDt.Value).TotalSeconds;
                    }
                    else
                    {
                        elapsed = loaded.Count;
                    }
                }

                var pt = new SamplePoint { Id = loaded.Count, ElapsedSec = elapsed, WallTime = ts };
                bool valid = true;
                for (int i = 0; i < 6; i++)
                {
                    if (!double.TryParse(cols[idxCell1 + i].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out pt.Cells[i]))
                    { valid = false; break; }
                }
                if (!valid) continue;

                if (idxA1 >= 0 && idxA1 + 5 < cols.Length)
                {
                    for (int i = 0; i < 6; i++)
                        double.TryParse(cols[idxA1 + i].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out pt.Taps[i]);
                }
                else
                {
                    double acc = 0;
                    for (int i = 0; i < 6; i++) { acc += pt.Cells[i]; pt.Taps[i] = acc; }
                }
                loaded.Add(pt);
            }

            var rowsOut = new List<object[]>(loaded.Count);
            if (Connected || WantConnection) Disconnect();
            lock (_sync)
            {
                _samples.Clear();
                _samples.AddRange(loaded);
                foreach (var p in loaded) rowsOut.Add(p.ToCompactArray());
            }

            res["ok"] = true;
            res["fileName"] = Path.GetFileName(path);
            res["lastId"] = loaded.Count > 0 ? loaded[loaded.Count - 1].Id : -1;
            res["rows"] = rowsOut;
            return res;
        }

        public bool SaveCsvSnapshot(string savePath, out string err)
        {
            err = "";
            try
            {
                var sb = new StringBuilder();
                sb.AppendLine("Elapsed_s,Timestamp,Cell1_V,Cell2_V,Cell3_V,Cell4_V,Cell5_V,Cell6_V,A1_V,A2_V,A3_V,A4_V,A5_V,A6_V");
                lock (_sync)
                {
                    foreach (var pt in _samples)
                    {
                        sb.Append(pt.ElapsedSec.ToString("F3", CultureInfo.InvariantCulture)).Append(',');
                        sb.Append(pt.WallTime);
                        for (int i = 0; i < 6; i++) sb.Append(',').Append(pt.Cells[i].ToString("F4", CultureInfo.InvariantCulture));
                        for (int i = 0; i < 6; i++) sb.Append(',').Append(pt.Taps[i].ToString("F4", CultureInfo.InvariantCulture));
                        sb.AppendLine();
                    }
                }
                File.WriteAllText(savePath, sb.ToString(), Encoding.UTF8);
                return true;
            }
            catch (Exception ex)
            {
                err = ex.Message;
                return false;
            }
        }

        public bool ExportStandaloneHtml(string savePath, out string err)
        {
            err = "";
            try
            {
                string template = File.ReadAllText(_uiHtmlPath, Encoding.UTF8);
                var rowsOut = new List<object[]>();
                bool rev;
                lock (_sync)
                {
                    rev = ReversedOrder;
                    foreach (var p in _samples) rowsOut.Add(p.ToCompactArray());
                }
                var ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
                var payload = new Dictionary<string, object>
                {
                    { "title", Path.GetFileNameWithoutExtension(savePath) },
                    { "exportedAt", DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") },
                    { "reversedOrder", rev },
                    { "rows", rowsOut }
                };
                string json = ser.Serialize(payload);
                string inject = "<script>window.__EMBEDDED_DATA__ = " + json + ";</script>";
                string output = template.Replace("<!--__EMBEDDED_DATA_PLACEHOLDER__-->", inject);
                File.WriteAllText(savePath, output, Encoding.UTF8);
                return true;
            }
            catch (Exception ex)
            {
                err = ex.Message;
                return false;
            }
        }

        public Dictionary<string, object> GetPollPayload(int sinceId)
        {
            LastClientPollUtc = DateTime.UtcNow;
            ClientHasConnected = true;

            var newRows = new List<object[]>();
            CalInfo calSnap;
            bool conn, want, log, rev;
            string port, fw, csv, msg;
            int logCnt, gen;

            lock (_sync)
            {
                for (int i = _samples.Count - 1; i >= 0; i--)
                {
                    if (_samples[i].Id <= sinceId)
                    {
                        for (int j = i + 1; j < _samples.Count; j++)
                            newRows.Add(_samples[j].ToCompactArray());
                        goto DoneScan;
                    }
                }
                for (int j = 0; j < _samples.Count; j++)
                    newRows.Add(_samples[j].ToCompactArray());
            DoneScan:
                calSnap = ActiveCal;
                conn = Connected;
                want = WantConnection;
                log = IsLogging;
                rev = ReversedOrder;
                port = TargetPort;
                fw = FwVersion;
                csv = CsvPath;
                msg = StatusMessage;
                logCnt = LoggedCount;
                gen = ResetGeneration;
            }

            return new Dictionary<string, object>
            {
                { "connected", conn },
                { "wantConnection", want },
                { "logging", log },
                { "reversedOrder", rev },
                { "port", port },
                { "fwVersion", fw },
                { "csvPath", csv },
                { "csvFileName", string.IsNullOrEmpty(csv) ? "" : Path.GetFileName(csv) },
                { "loggedCount", logCnt },
                { "statusMessage", msg },
                { "resetGeneration", gen },
                { "calInfo", calSnap },
                { "rows", newRows }
            };
        }

        public List<Dictionary<string, string>> ScanPorts()
        {
            var list = new List<Dictionary<string, string>>();
            string[] ports = SerialPort.GetPortNames();
            Array.Sort(ports, StringComparer.OrdinalIgnoreCase);

            var descMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                using (var searcher = new ManagementObjectSearcher("SELECT Name FROM Win32_PnPEntity WHERE Name LIKE '%(COM%'"))
                using (var results = searcher.Get())
                {
                    foreach (ManagementObject obj in results)
                    {
                        string name = obj["Name"] as string;
                        if (!string.IsNullOrEmpty(name))
                        {
                            Match m = Regex.Match(name, @"\((COM\d+)\)", RegexOptions.IgnoreCase);
                            if (m.Success) descMap[m.Groups[1].Value] = name;
                        }
                    }
                }
            }
            catch { }

            foreach (string p in ports)
            {
                string disp;
                if (!descMap.TryGetValue(p, out disp)) disp = p;
                list.Add(new Dictionary<string, string> { { "port", p }, { "display", disp } });
            }
            return list;
        }

        public string CheckUsbProblem()
        {
            try
            {
                using (var searcher = new ManagementObjectSearcher("SELECT Name, DeviceID, ConfigManagerErrorCode FROM Win32_PnPEntity WHERE ConfigManagerErrorCode <> 0"))
                using (var results = searcher.Get())
                {
                    foreach (ManagementObject obj in results)
                    {
                        string name = (obj["Name"] as string) ?? "";
                        string devId = (obj["DeviceID"] as string) ?? "";
                        if (Regex.IsMatch(devId, @"VID_0000&PID_000", RegexOptions.IgnoreCase) ||
                            Regex.IsMatch(name, @"Descriptor Request Failed|Unknown USB Device", RegexOptions.IgnoreCase))
                        {
                            return "USB_ERROR_43";
                        }
                        if (Regex.IsMatch(name, @"USB2\.0-Serial|FT232|CH340|CP210|USB Serial|Arduino", RegexOptions.IgnoreCase) ||
                            Regex.IsMatch(devId, @"VID_1A86|VID_0403|VID_2341|VID_10C4", RegexOptions.IgnoreCase))
                        {
                            return "MISSING_DRIVER";
                        }
                    }
                }
            }
            catch { }
            return "";
        }

        public string ReadUiHtml() { return File.ReadAllText(_uiHtmlPath, Encoding.UTF8); }
    }

    public static class DialogHelper
    {
        public static string ShowSaveDialog(string title, string filter, string currentPath)
        {
            string chosen = null;
            var t = new Thread(() =>
            {
                Application.EnableVisualStyles();
                using (var owner = new Form { TopMost = true, ShowInTaskbar = false, WindowState = FormWindowState.Minimized })
                using (var dlg = new SaveFileDialog { Title = title, Filter = filter })
                {
                    try
                    {
                        if (!string.IsNullOrWhiteSpace(currentPath))
                        {
                            dlg.FileName = Path.GetFileName(currentPath);
                            string dir = Path.GetDirectoryName(currentPath);
                            if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir)) dlg.InitialDirectory = dir;
                        }
                    }
                    catch { }
                    owner.Show();
                    owner.Hide();
                    if (dlg.ShowDialog(owner) == DialogResult.OK) chosen = dlg.FileName;
                }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            t.Join();
            return chosen;
        }

        public static string ShowOpenDialog(string title, string filter, string initialDir)
        {
            string chosen = null;
            var t = new Thread(() =>
            {
                Application.EnableVisualStyles();
                using (var owner = new Form { TopMost = true, ShowInTaskbar = false, WindowState = FormWindowState.Minimized })
                using (var dlg = new OpenFileDialog { Title = title, Filter = filter })
                {
                    try
                    {
                        if (!string.IsNullOrEmpty(initialDir) && Directory.Exists(initialDir)) dlg.InitialDirectory = initialDir;
                    }
                    catch { }
                    owner.Show();
                    owner.Hide();
                    if (dlg.ShowDialog(owner) == DialogResult.OK) chosen = dlg.FileName;
                }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            t.Join();
            return chosen;
        }
    }

    public class LocalHttpServer
    {
        private readonly TcpListener _listener;
        private readonly Engine _engine;
        private volatile bool _running = true;
        public int Port { get; private set; }

        public LocalHttpServer(Engine engine)
        {
            _engine = engine;
            _listener = new TcpListener(IPAddress.Loopback, 0);
            _listener.Start();
            Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            var acceptThread = new Thread(AcceptLoop) { IsBackground = true, Name = "HttpAccept" };
            acceptThread.Start();
        }

        public void Stop()
        {
            _running = false;
            try { _listener.Stop(); } catch { }
        }

        private void AcceptLoop()
        {
            while (_running)
            {
                try
                {
                    TcpClient client = _listener.AcceptTcpClient();
                    ThreadPool.QueueUserWorkItem(_ => HandleClient(client));
                }
                catch
                {
                    if (!_running) break;
                }
            }
        }

        private void HandleClient(TcpClient client)
        {
            using (client)
            {
                try
                {
                    client.ReceiveTimeout = 4000;
                    client.SendTimeout = 8000;
                    using (NetworkStream ns = client.GetStream())
                    {
                        string method, rawUrl, body;
                        if (!ReadHttpRequest(ns, out method, out rawUrl, out body)) return;

                        string path = rawUrl;
                        string query = "";
                        int qIdx = rawUrl.IndexOf('?');
                        if (qIdx >= 0) { path = rawUrl.Substring(0, qIdx); query = rawUrl.Substring(qIdx + 1); }

                        if (path == "/" || path == "/index.html")
                        {
                            WriteResponse(ns, "200 OK", "text/html; charset=utf-8", _engine.ReadUiHtml());
                            return;
                        }

                        var ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
                        Dictionary<string, object> reqJson = null;
                        if (!string.IsNullOrWhiteSpace(body))
                        {
                            try { reqJson = ser.Deserialize<Dictionary<string, object>>(body); } catch { }
                        }

                        object resultObj = RouteApi(path, query, reqJson);
                        WriteResponse(ns, "200 OK", "application/json; charset=utf-8", ser.Serialize(resultObj));
                    }
                }
                catch { }
            }
        }

        private object RouteApi(string path, string query, Dictionary<string, object> body)
        {
            if (path == "/api/poll")
            {
                int since = -1;
                if (query.StartsWith("since=")) int.TryParse(query.Substring(6), out since);
                return _engine.GetPollPayload(since);
            }
            if (path == "/api/ports")
            {
                return new Dictionary<string, object> {
                    { "ports", _engine.ScanPorts() },
                    { "usbProblem", _engine.CheckUsbProblem() }
                };
            }
            if (path == "/api/connect")
            {
                string port = GetStr(body, "port");
                int intervalMs = GetInt(body, "intervalMs", 100);
                string err;
                bool ok = _engine.Connect(port, intervalMs, out err);
                return new Dictionary<string, object> { { "ok", ok }, { "error", err } };
            }
            if (path == "/api/disconnect")
            {
                _engine.Disconnect();
                return new Dictionary<string, object> { { "ok", true } };
            }
            if (path == "/api/interval")
            {
                int ms = GetInt(body, "intervalMs", 100);
                int minAllowed = _engine.IsLegacyV1Fw ? 100 : 25;
                _engine.SampleIntervalMs = Math.Max(minAllowed, ms);
                _engine.SendRawLine("INTERVAL " + _engine.SampleIntervalMs);
                return new Dictionary<string, object> { { "ok", true }, { "effectiveMs", _engine.SampleIntervalMs } };
            }
            if (path == "/api/clear")
            {
                _engine.ClearGraph();
                return new Dictionary<string, object> { { "ok", true } };
            }
            if (path == "/api/browse-save")
            {
                string defCsv = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "battery_log_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".csv");
                string chosen = DialogHelper.ShowSaveDialog("Choose Where to Save Overnight Battery CSV Log", "CSV Files (*.csv)|*.csv|All Files (*.*)|*.*", defCsv);
                if (!string.IsNullOrEmpty(chosen)) _engine.CsvPath = chosen;
                return new Dictionary<string, object> { { "path", chosen ?? "" } };
            }
            if (path == "/api/log-start")
            {
                string csvPath = GetStr(body, "csvPath");
                string port = GetStr(body, "port");
                int ms = GetInt(body, "intervalMs", 100);
                bool reset = GetBool(body, "resetTimer", false);
                string finalPath, err;
                bool ok = _engine.StartLogging(csvPath, port, ms, reset, out finalPath, out err);
                return new Dictionary<string, object> { { "ok", ok }, { "csvPath", finalPath }, { "error", err } };
            }
            if (path == "/api/log-stop")
            {
                _engine.StopLogging();
                return new Dictionary<string, object> { { "ok", true } };
            }
            if (path == "/api/open-csv")
            {
                string dir = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
                string chosen = DialogHelper.ShowOpenDialog("Open Battery Log CSV (v1, v2, or v3)", "CSV Files (*.csv)|*.csv|All Files (*.*)|*.*", dir);
                if (string.IsNullOrEmpty(chosen)) return new Dictionary<string, object> { { "ok", false } };
                return _engine.LoadCsvIntoViewer(chosen);
            }
            if (path == "/api/save-csv-snapshot")
            {
                string defCsv = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "battery_snapshot_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".csv");
                string chosen = DialogHelper.ShowSaveDialog("Save Recorded Data as CSV", "CSV Files (*.csv)|*.csv", defCsv);
                if (string.IsNullOrEmpty(chosen)) return new Dictionary<string, object> { { "ok", false } };
                string err;
                bool ok = _engine.SaveCsvSnapshot(chosen, out err);
                return new Dictionary<string, object> { { "ok", ok }, { "path", chosen }, { "error", err } };
            }
            if (path == "/api/export-html")
            {
                string defaultHtml = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "battery_report_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".html");
                string chosen = DialogHelper.ShowSaveDialog("Save Standalone Interactive HTML Graph", "Interactive HTML Graph (*.html)|*.html", defaultHtml);
                if (string.IsNullOrEmpty(chosen)) return new Dictionary<string, object> { { "ok", false } };
                string err;
                bool ok = _engine.ExportStandaloneHtml(chosen, out err);
                return new Dictionary<string, object> { { "ok", ok }, { "path", chosen }, { "error", err } };
            }
            if (path == "/api/cal-enter")
            {
                _engine.InWizard = true;
                _engine.SendCommandAndWait("PAUSE", "#OK", 1500);
                _engine.SendCommandAndWait("GETCAL", "#CAL_INFO", 1500);
                return new Dictionary<string, object> { { "ok", true } };
            }
            if (path == "/api/cal-exit")
            {
                _engine.InWizard = false;
                _engine.SendCommandAndWait("RESUME", "#OK", 1000);
                return new Dictionary<string, object> { { "ok", true } };
            }
            if (path == "/api/cal-status")
            {
                if (!_engine.Connected) return new Dictionary<string, object> { { "ok", false } };
                _engine.SendCommandAndWait("READRAW", "#RAW", 1200);
                return new Dictionary<string, object> {
                    { "ok", true },
                    { "calInfo", _engine.ActiveCal },
                    { "rawAdc", _engine.LastRawAdc },
                    { "rawVolts", _engine.LastRawVolts }
                };
            }
            if (path == "/api/cal-step1")
            {
                int mask = GetInt(body, "mask", 63);
                double v1 = GetDouble(body, "voltage", 0);
                string cmd = string.Format(CultureInfo.InvariantCulture, "CAL1 {0} {1:F4}", mask, v1);
                string resp = _engine.SendCommandAndWait(cmd, "#CAL1_OK", 2500);
                bool ok = resp != null && resp.StartsWith("#CAL1_OK");
                return new Dictionary<string, object> { { "ok", ok }, { "error", ok ? "" : (resp ?? "Timeout") } };
            }
            if (path == "/api/cal-step2")
            {
                int mask = GetInt(body, "mask", 63);
                double v2 = GetDouble(body, "voltage", 0);
                string cmd = string.Format(CultureInfo.InvariantCulture, "CAL2 {0} {1:F4}", mask, v2);
                string resp = _engine.SendCommandAndWait(cmd, "#CAL2_OK", 2500);
                bool ok = resp != null && resp.StartsWith("#CAL2_OK");
                if (ok) _engine.SendCommandAndWait("GETCAL", "#CAL_INFO", 1500);
                return new Dictionary<string, object> {
                    { "ok", ok },
                    { "slot", _engine.ActiveCal.slot },
                    { "seq", _engine.ActiveCal.seq },
                    { "error", ok ? "" : (resp ?? "Timeout") }
                };
            }
            if (path == "/api/cal-reset")
            {
                int mask = GetInt(body, "mask", 63);
                string resp = _engine.SendCommandAndWait("RESETCAL " + mask, "#RESET_OK", 2500);
                bool ok = resp != null && resp.StartsWith("#RESET_OK");
                if (ok) _engine.SendCommandAndWait("GETCAL", "#CAL_INFO", 1500);
                return new Dictionary<string, object> {
                    { "ok", ok },
                    { "slot", _engine.ActiveCal.slot },
                    { "seq", _engine.ActiveCal.seq }
                };
            }
            if (path == "/api/window-closed")
            {
                if (!_engine.IsLogging) _engine.ShutdownRequested = true;
                return new Dictionary<string, object> { { "ok", true } };
            }

            return new Dictionary<string, object> { { "ok", false }, { "error", "Unknown endpoint" } };
        }

        private static string GetStr(Dictionary<string, object> d, string k)
        {
            if (d == null || !d.ContainsKey(k) || d[k] == null) return "";
            return d[k].ToString();
        }
        private static int GetInt(Dictionary<string, object> d, string k, int defVal)
        {
            if (d == null || !d.ContainsKey(k) || d[k] == null) return defVal;
            int v; return int.TryParse(d[k].ToString(), out v) ? v : defVal;
        }
        private static double GetDouble(Dictionary<string, object> d, string k, double defVal)
        {
            if (d == null || !d.ContainsKey(k) || d[k] == null) return defVal;
            double v; return double.TryParse(d[k].ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out v) ? v : defVal;
        }
        private static bool GetBool(Dictionary<string, object> d, string k, bool defVal)
        {
            if (d == null || !d.ContainsKey(k) || d[k] == null) return defVal;
            bool v; return bool.TryParse(d[k].ToString(), out v) ? v : defVal;
        }

        private static bool ReadHttpRequest(NetworkStream ns, out string method, out string rawUrl, out string body)
        {
            method = ""; rawUrl = ""; body = "";
            byte[] buf = new byte[16384];
            int total = 0;
            int headerEnd = -1;
            int contentLength = 0;

            while (total < buf.Length)
            {
                int n = ns.Read(buf, total, buf.Length - total);
                if (n <= 0) break;
                total += n;
                if (headerEnd < 0)
                {
                    headerEnd = FindHeaderEnd(buf, total);
                    if (headerEnd >= 0)
                    {
                        string hdrText = Encoding.ASCII.GetString(buf, 0, headerEnd);
                        string[] lines = hdrText.Split(new[] { "\r\n" }, StringSplitOptions.None);
                        if (lines.Length == 0) return false;
                        string[] reqLine = lines[0].Split(' ');
                        if (reqLine.Length < 2) return false;
                        method = reqLine[0];
                        rawUrl = reqLine[1];
                        foreach (string h in lines)
                        {
                            if (h.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                                int.TryParse(h.Substring(15).Trim(), out contentLength);
                        }
                    }
                }
                if (headerEnd >= 0 && total >= headerEnd + 4 + contentLength) break;
            }
            if (headerEnd < 0) return false;
            if (contentLength > 0 && total >= headerEnd + 4)
            {
                int bodyBytes = Math.Min(contentLength, total - (headerEnd + 4));
                body = Encoding.UTF8.GetString(buf, headerEnd + 4, bodyBytes);
            }
            return true;
        }

        private static int FindHeaderEnd(byte[] buf, int len)
        {
            for (int i = 0; i <= len - 4; i++)
            {
                if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10) return i;
            }
            return -1;
        }

        private static void WriteResponse(NetworkStream ns, string status, string contentType, string bodyText)
        {
            byte[] bodyBytes = Encoding.UTF8.GetBytes(bodyText);
            string hdr = "HTTP/1.1 " + status + "\r\n" +
                         "Content-Type: " + contentType + "\r\n" +
                         "Content-Length: " + bodyBytes.Length + "\r\n" +
                         "Cache-Control: no-store\r\n" +
                         "Connection: close\r\n\r\n";
            byte[] hdrBytes = Encoding.ASCII.GetBytes(hdr);
            ns.Write(hdrBytes, 0, hdrBytes.Length);
            ns.Write(bodyBytes, 0, bodyBytes.Length);
            ns.Flush();
        }
    }
}
'@

Add-Type -TypeDefinition $csharpCode -ReferencedAssemblies @(
    "System.dll",
    "System.Management.dll",
    "System.Windows.Forms.dll",
    "System.Drawing.dll",
    "System.Web.Extensions.dll"
)

# --- Start Backend Engine & Local HTTP Server ---
$uiHtmlPath = Join-Path $PSScriptRoot "ui.html"
if (-not (Test-Path $uiHtmlPath)) {
    [System.Windows.Forms.MessageBox]::Show("Missing required file: $uiHtmlPath", "Battery Cell Monitor v3", "OK", "Error") | Out-Null
    exit 1
}

$defaultCsvPath = Join-Path ([Environment]::GetFolderPath("MyDocuments")) ("battery_log_{0}.csv" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
$engine = New-Object BatteryCellMonitorV3.Engine($uiHtmlPath, $defaultCsvPath)
$server = New-Object BatteryCellMonitorV3.LocalHttpServer($engine)
$url = "http://127.0.0.1:$($server.Port)/"

# --- Launch Isolated, Extension-Free App Window via Edge (Fallback: Chrome / Default Browser) ---
$profileDir = Join-Path $env:TEMP "BatteryCellMonitor_v3_BrowserProfile"
if (-not (Test-Path $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force | Out-Null }

$browserArgs = @(
    "--app=$url",
    "--user-data-dir=`"$profileDir`"",
    "--disable-extensions",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-features=msEdgeSidebarV2",
    "--window-size=1320,840",
    "--new-window"
)

$launched = $false
$edgePath = $null
try {
    $reg = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe" -ErrorAction SilentlyContinue
    if ($reg -and (Test-Path $reg.'(default)')) { $edgePath = $reg.'(default)' }
} catch {}

if ($edgePath) {
    Start-Process -FilePath $edgePath -ArgumentList $browserArgs
    $launched = $true
} else {
    $chromePath = $null
    try {
        $regC = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" -ErrorAction SilentlyContinue
        if ($regC -and (Test-Path $regC.'(default)')) { $chromePath = $regC.'(default)' }
    } catch {}
    if ($chromePath) {
        Start-Process -FilePath $chromePath -ArgumentList $browserArgs
        $launched = $true
    }
}

if (-not $launched) {
    Start-Process $url
}

# --- Keep Server Alive Until User Closes App Window ---
$startUtc = [DateTime]::UtcNow
try {
    while ($true) {
        Start-Sleep -Milliseconds 400
        if ($engine.ShutdownRequested -and -not $engine.IsLogging) {
            Start-Sleep -Milliseconds 600
            if ($engine.ShutdownRequested -and -not $engine.IsLogging) { break }
        }
        if ($engine.ClientHasConnected) {
            $silentSec = ([DateTime]::UtcNow - $engine.LastClientPollUtc).TotalSeconds
            if ($silentSec -gt 8.0 -and -not $engine.IsLogging) {
                break
            }
        } else {
            if (([DateTime]::UtcNow - $startUtc).TotalSeconds -gt 30.0) {
                break
            }
        }
    }
} finally {
    $server.Stop()
    $engine.Stop()
}
