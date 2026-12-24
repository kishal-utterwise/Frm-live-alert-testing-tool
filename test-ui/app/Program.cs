using System.Globalization;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Frm.Data;
using Frm.Helpers;
using Frm.Models.Domains;
using Frm.Models.DTO.LiveAlertDto;
using Microsoft.EntityFrameworkCore;
using Oracle.ManagedDataAccess.Client;
using static Frm.EnumHelper.EnumHelper;

var encFile = Environment.GetEnvironmentVariable("FRM_CONFIG_FILE") ?? @"D:\CBS\bankconfigOracle.enc";
const int FirstTestTransactionId = 900001;
const int LastTestTransactionId = 989_999_999;

var port = Environment.GetEnvironmentVariable("FRM_TEST_UI_PORT") ?? "5199";

// ---------- FRM connection: decrypted exactly as FRM's Program.cs does, never printed ----------
var configKey = Environment.GetEnvironmentVariable("CONFIG_KEY");
if (string.IsNullOrEmpty(configKey))
    return Fail("CONFIG_KEY is not set.");
if (!File.Exists(encFile))
    return Fail($"{encFile} not found.");

string connectionString;
string? dbPassword;
try
{
    var config = JsonNode.Parse(DecryptConfig(encFile, configKey));
    var provider = config?["FRM"]?["database"]?["name"]?.GetValue<string>();
    connectionString = config?["FRM"]?["database"]?["connectionString"]?.GetValue<string>() ?? "";
    if (!string.Equals(provider, "ORACLE", StringComparison.OrdinalIgnoreCase))
        return Fail("FRM database in the config is not ORACLE; this tool only runs against the local Oracle FRM_DB.");
    var csb = new OracleConnectionStringBuilder(connectionString);
    dbPassword = csb.Password;
    if (!IsLocalFrmDb(csb.DataSource))
        return Fail("Refusing to start: the FRM database is not localhost:1521/FRM_DB.");
}
catch (Exception ex)
{
    return Fail("Could not read the FRM config (wrong CONFIG_KEY?): " + ex.GetType().Name);
}

DbContextOptions<FrmDbContext> dbOptions = new DbContextOptionsBuilder<FrmDbContext>()
    .UseOracle(connectionString)
    .Options;
FrmDbContext NewDb() => new(dbOptions);

// ---------- Web host ----------
var webRoot = FindWebRoot();
var builder = WebApplication.CreateBuilder(new WebApplicationOptions
{
    Args = args,
    ContentRootPath = Path.GetDirectoryName(webRoot)!,
    WebRootPath = webRoot
});
builder.Logging.ClearProviders();
builder.Logging.AddSimpleConsole(o => o.SingleLine = true);
builder.Logging.SetMinimumLevel(LogLevel.Warning);
builder.WebHost.UseUrls($"http://localhost:{port}");
builder.Services.AddHttpClient("frm", c => c.Timeout = TimeSpan.FromSeconds(60));
builder.Services.ConfigureHttpJsonOptions(o => o.SerializerOptions.PropertyNamingPolicy = null);

var app = builder.Build();
app.UseDefaultFiles();
// The page changes with every tool update; without this the browser keeps serving an old index.html / app.js.
app.UseStaticFiles(new StaticFileOptions { OnPrepareResponse = c => c.Context.Response.Headers.CacheControl = "no-cache" });

// Every error goes to the UI as { error }, with anything that looks like the connection string or password removed.
app.Use(async (ctx, next) =>
{
    try { await next(); }
    catch (Exception ex)
    {
        ctx.Response.StatusCode = 500;
        await ctx.Response.WriteAsJsonAsync(new { error = Scrub(Describe(ex)) });
    }
});

app.MapGet("/api/info", async () =>
{
    await using var db = NewDb();
    var maxTxn24h = await db.FRM_TXN_24H.Where(x => x.Id >= FirstTestTransactionId && x.Id <= LastTestTransactionId)
        .MaxAsync(x => (int?)x.Id) ?? 0;
    var maxEvidence = await db.FRM_ALERT_GENERATED_FOR_DATA
        .Where(x => x.sourceType == "LIVE_TRANSACTION" && x.sourceRecordId >= FirstTestTransactionId && x.sourceRecordId <= LastTestTransactionId)
        .MaxAsync(x => (int?)x.sourceRecordId) ?? 0;
    return Results.Ok(new
    {
        database = "localhost:1521/FRM_DB",
        today = DateTime.Now.ToString("yyyy-MM-dd"),
        nextTransactionId = Math.Max(FirstTestTransactionId, Math.Max(maxTxn24h, maxEvidence) + 1)
    });
});

app.MapGet("/api/accounts", async () =>
{
    await using var db = NewDb();
    var accounts = await db.ACCOUNT.AsNoTracking()
        .Where(a => a.isDeleted != true)
        .OrderBy(a => a.id)
        .Take(1000)
        .Select(a => new { a.id, a.accountNumber, a.branch_Id })
        .ToListAsync();
    var accountIds = accounts.Select(a => a.id).ToList();
    var links = await (from ac in db.ACCOUNT_CUSTOMER.AsNoTracking()
                       join c in db.CUSTOMER_DETAILS.AsNoTracking() on ac.customer_Id equals c.id
                       where ac.account_Id != null && accountIds.Contains(ac.account_Id.Value)
                       orderby ac.id
                       select new { accountId = ac.account_Id!.Value, customerId = c.id, c.ucic, relation = ac.customerAccountRelationshipType })
                      .ToListAsync();
    return Results.Ok(accounts.Select(a => new
    {
        a.id,
        a.accountNumber,
        a.branch_Id,
        customers = links.Where(l => l.accountId == a.id).Select(l => new { id = l.customerId, l.ucic, relation = l.relation?.ToString() })
    }));
});

// Produces a fresh test customer + account + link, so a test can start from an account with no rule state.
// Ids are MAX+1: local identity sequences lag rows that were seeded with explicit ids.
app.MapPost("/api/produce", async (ProduceRequest body) =>
{
    var branchId = body.BranchId ?? 201;
    await using var db = NewDb();
    if (!await db.BRANCH.AnyAsync(b => b.id == branchId))
        return Results.BadRequest(new { error = $"Branch {branchId} does not exist in FRM_DB." });

    await using var tx = await db.Database.BeginTransactionAsync();
    var now = DateTime.Now;
    var customerId = (await db.CUSTOMER_DETAILS.MaxAsync(c => (int?)c.id) ?? 0) + 1;
    var accountId = (await db.ACCOUNT.MaxAsync(a => (int?)a.id) ?? 0) + 1;
    var linkId = (await db.ACCOUNT_CUSTOMER.MaxAsync(l => (int?)l.id) ?? 0) + 1;

    db.CUSTOMER_DETAILS.Add(new CUSTOMER_DETAILS
    {
        id = customerId,
        isIndividual = true,
        ucic = $"TSTUI{customerId:000000}",
        riskCategory = "LOW",
        rekycDueOn = now.AddYears(1),
        branchId = branchId,
        status = "ACTIVE",
        createdAt = now,
        updatedAt = now
    });
    db.ACCOUNT.Add(new ACCOUNT
    {
        id = accountId,
        accountNumber = $"TSTUI{accountId:000000}",
        accountCode = $"TSTUI{accountId:000000}",
        branch_Id = branchId,
        currentStatus = Frm.EnumHelper.AccountsEnumHelper.AccountStatus.Active,
        dateOfOpening = DateOnly.FromDateTime(now),
        actualBalance = 0,
        createdAt = now,
        updatedAt = now,
        isDeleted = false
    });
    db.ACCOUNT_CUSTOMER.Add(new ACCOUNT_CUSTOMER
    {
        id = linkId,
        account_Id = accountId,
        customer_Id = customerId,
        customerAccountRelationshipType = Frm.EnumHelper.AccountsEnumHelper.AccountCustomerRelationshipType.PRIMARY
    });
    await db.SaveChangesAsync();
    await tx.CommitAsync();
    return Results.Ok(new { accountId, accountNumber = $"TSTUI{accountId:000000}", customerId, ucic = $"TSTUI{customerId:000000}", branchId });
});

app.MapGet("/api/rules", async () =>
{
    await using var db = NewDb();
    return Results.Ok(await LoadActiveRules(db));
});

app.MapGet("/api/rules/{id:int}/json", async (int id) =>
{
    await using var db = NewDb();
    var rule = await db.FRM_RULE.AsNoTracking().Where(r => r.id == id).Select(r => new { r.id, r.code, r.jsonString }).FirstOrDefaultAsync();
    var history = await db.FRM_RULE_HISTORY.AsNoTracking().Where(h => h.frmRule_Id == id).OrderBy(h => h.versionNo)
        .Select(h => new { h.id, h.versionNo, h.jsonString }).ToListAsync();
    return Results.Ok(new { rule, history });
});

// The FRM rule view/edit screens need a GROUP at the root of conditionTree; a bare CONDITION root shows no condition.
// Wraps such a root in an AND group in FRM_RULE and every FRM_RULE_HISTORY row; old JSON is written to backup\ first.
app.MapPost("/api/rules/{id:int}/wrap-root-condition", async (int id) =>
{
    await using var db = NewDb();
    var rule = await db.FRM_RULE.FirstOrDefaultAsync(r => r.id == id);
    if (rule == null)
        return Results.NotFound(new { error = $"Rule {id} not found" });
    var histories = await db.FRM_RULE_HISTORY.Where(h => h.frmRule_Id == id).ToListAsync();

    var backupDir = Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(webRoot)!)!, "backup");
    Directory.CreateDirectory(backupDir);
    await File.WriteAllTextAsync(Path.Combine(backupDir, $"rule{id}-{DateTime.Now:yyyyMMdd-HHmmss}.json"),
        JsonSerializer.Serialize(new { rule = new { rule.id, rule.jsonString }, history = histories.Select(h => new { h.id, h.versionNo, h.jsonString }) },
            new JsonSerializerOptions { WriteIndented = true }));

    string? Wrap(string json)
    {
        var root = JsonNode.Parse(json)!.AsObject();
        if (root["conditionTree"] is not JsonObject tree || tree["nodeType"]?.ToString() != "CONDITION")
            return null;
        root["conditionTree"] = new JsonObject
        {
            ["Order"] = 1,
            ["nodeType"] = "GROUP",
            ["logicalOperator"] = "AND",
            ["condition"] = null,
            ["children"] = new JsonArray(tree.DeepClone())
        };
        return root.ToJsonString();
    }

    var changed = new List<string>();
    if (Wrap(rule.jsonString) is { } newRuleJson)
    {
        rule.jsonString = newRuleJson;
        changed.Add($"FRM_RULE {rule.id}");
    }
    foreach (var h in histories)
        if (Wrap(h.jsonString) is { } newHistoryJson)
        {
            h.jsonString = newHistoryJson;
            changed.Add($"FRM_RULE_HISTORY {h.id} (v{h.versionNo})");
        }
    await db.SaveChangesAsync();
    return Results.Ok(new { ruleId = id, changed });
});

// Children first: FRM_ALERT_DOCUMENT -> FRM_ALERT_INVESTIGATION_DATA, both and the evidence rows -> FRM_ALERTS.
app.MapPost("/api/alerts/delete-all", async (DeleteAllRequest body) =>
{
    if (body.Confirm != "DELETE")
        return Results.BadRequest(new { error = "Type DELETE to confirm." });
    await using var db = NewDb();
    await using var tx = await db.Database.BeginTransactionAsync();
    var documents = await db.FRM_ALERT_DOCUMENT.ExecuteDeleteAsync();
    var investigations = await db.FRM_ALERT_INVESTIGATION_DATA.ExecuteDeleteAsync();
    var evidence = await db.FRM_ALERT_GENERATED_FOR_DATA.ExecuteDeleteAsync();
    var alerts = await db.FRM_ALERTS.ExecuteDeleteAsync();
    await tx.CommitAsync();
    return Results.Ok(new { alerts, evidence, investigations, documents });
});

// Runs FRM's own nightly jobs once, unchanged; their per-step console lines are captured for the page.
app.MapPost("/api/jobs/{name}", async (string name, JobRunRequest? body) =>
{
    DateTime? runAt = null;
    if (!string.IsNullOrWhiteSpace(body?.RunAt))
    {
        if (!DateTime.TryParse(body.RunAt, CultureInfo.InvariantCulture, DateTimeStyles.None, out var parsed))
            return Results.BadRequest(new { error = $"Run time '{body.RunAt}' is not a valid date/time." });
        runAt = DateTime.SpecifyKind(parsed, DateTimeKind.Unspecified);
    }

    var factory = new ToolDbContextFactory(NewDb);
    Quartz.IJob job = name switch
    {
        "account-summary" => new Frm.CommonUtitlities.BackgroundJobHelper.FrmAccountSummaryJob(factory),
        "customer-summary" => new Frm.CommonUtitlities.BackgroundJobHelper.FrmCustomerSummaryJob(factory),
        _ => throw new ArgumentException($"Unknown job '{name}'")
    };

    await JobRunLock.WaitAsync();
    var original = Console.Out;
    var captured = new StringWriter();
    var sw = Stopwatch.StartNew();
    // Each job keeps its FRM_JOB_STATE rows under "<job class>.<step>"; a step skipped as "already ran today" saves nothing, so match by name.
    var statePrefix = job.GetType().Name + ".";
    var stateRowsSet = 0;
    try
    {
        Console.SetOut(new TeeWriter(original, captured));
        await job.Execute(JobContextProxy.Create());
        // A failed step left its state unchanged on purpose so the next run re-reads; don't mark it as read.
        if (runAt != null && !captured.ToString().Contains(" failed"))
        {
            await using var db = NewDb();
            stateRowsSet = await db.FRM_JOB_STATE
                .Where(s => s.jobName.StartsWith(statePrefix))
                .ExecuteUpdateAsync(s => s
                    .SetProperty(x => x.lastRunAt, runAt)
                    .SetProperty(x => x.updatedAt, runAt));
        }
    }
    finally
    {
        Console.SetOut(original);
        JobRunLock.Release();
    }
    var lines = Scrub(captured.ToString()).Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
    return Results.Ok(new
    {
        job = job.GetType().Name,
        seconds = Math.Round(sw.Elapsed.TotalSeconds, 1),
        failed = lines.Any(l => l.Contains(" failed")),
        lines,
        runAt = runAt?.ToString("yyyy-MM-dd HH:mm:ss"),
        stateRowsSet
    });
});

app.MapGet("/api/state/{accountId:int}", async (int accountId) =>
{
    await using var db = NewDb();
    var (summary, txn24hCount, txn24h) = await ReadAccountState(db, accountId, 20);
    return Results.Ok(new { summary, txn24hCount, txn24h });
});

app.MapPost("/api/send", async (SendRequest body, IHttpClientFactory httpFactory) =>
{
    if (body.Transaction == null)
        return Results.BadRequest(new { error = "transaction is missing" });
    if (!Uri.TryCreate(body.FrmBaseUrl?.Trim().TrimEnd('/'), UriKind.Absolute, out var baseUri) || (baseUri.Scheme != "http" && baseUri.Scheme != "https"))
        return Results.BadRequest(new { error = "FRM base URL must be an http(s) URL" });

    var requestJson = body.Transaction.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
    var transaction = JsonSerializer.Deserialize<LiveTransactionRequestDto>(requestJson, new JsonSerializerOptions(JsonSerializerDefaults.Web))
        ?? throw new InvalidOperationException("transaction could not be read");
    if (transaction.account_Id == null || transaction.transactionId == null || transaction.amount == null || transaction.transactionDateTime == null || transaction.type == null)
        return Results.BadRequest(new { error = "transactionId, account_Id, type, amount and transactionDateTime are required" });
    var accountId = transaction.account_Id.Value;
    var result = new SendResult { RequestJson = requestJson, UpdateSummaryRequested = body.UpdateSummary, IsResend = body.IsResend };

    // a. State before
    await using (var db = NewDb())
    {
        var before = await ReadAccountState(db, accountId, 20);
        result.SummaryBefore = before.summary;
        result.Txn24hCountBefore = before.txn24hCount;
        result.NewestAlertIdBefore = await db.FRM_ALERTS.MaxAsync(a => (int?)a.id) ?? 0;
    }

    // Same rule set and router FRM uses (fresh cache, so a rule edited a moment ago is seen here; FRM's own cache can lag up to 5 min).
    IReadOnlyList<LiveRule> liveRules;
    using (var liveCache = new FrmLiveCache())
    await using (var db = NewDb())
        liveRules = await liveCache.GetLiveRulesAsync(DateOnly.FromDateTime(transaction.transactionDateTime.Value), db);
    result.Routing = DescribeRouting(transaction, liveRules);

    // b. FRM evaluate API
    var http = httpFactory.CreateClient("frm");
    using var message = new HttpRequestMessage(HttpMethod.Post, new Uri(baseUri, "/common/frm/live-alerts/evaluate-transaction"))
    {
        Content = new StringContent(requestJson, Encoding.UTF8, "application/json")
    };
    message.Headers.TryAddWithoutValidation("Authorization", "Bearer test");
    var sw = Stopwatch.StartNew();
    bool evaluateOk;
    try
    {
        using var response = await http.SendAsync(message);
        result.ResponseStatus = (int)response.StatusCode;
        result.ResponseText = await response.Content.ReadAsStringAsync();
        evaluateOk = response.IsSuccessStatusCode;
        try { result.Response = JsonNode.Parse(result.ResponseText); } catch { }
        if (result.Response?["statusMessage"]?.ToString() == "FAIL")
            evaluateOk = false;
    }
    catch (Exception ex)
    {
        evaluateOk = false;
        result.Errors.Add($"FRM call to {baseUri} failed: {Scrub(Describe(ex))}");
    }
    result.CallMilliseconds = Math.Round(sw.Elapsed.TotalMilliseconds, 1);
    if (!evaluateOk && result.ResponseStatus != null)
        result.Errors.Add($"FRM evaluate returned HTTP {result.ResponseStatus}: {Scrub(result.Response?["displayMessage"]?.ToString() ?? result.ResponseText ?? "")}");

    // c. Existing summary updater from FRM, unchanged. Skipped when evaluate failed, so the state does not move past FRM.
    if (body.UpdateSummary && evaluateOk)
    {
        await using var db = NewDb();
        result.SummaryRowsWritten = await new FrmLiveFunctions(db, null!).ApplyTransactionToSummaryAsync(transaction, liveRules);
        result.SummaryUpdateRan = true;
    }

    // d. State after, e. alerts and evidence
    await using (var db = NewDb())
    {
        var after = await ReadAccountState(db, accountId, 20);
        result.SummaryAfter = after.summary;
        result.Txn24hCountAfter = after.txn24hCount;
        result.Txn24hRowForThisTxn = await db.FRM_TXN_24H.AsNoTracking().Where(x => x.Id == transaction.transactionId.Value).Select(Txn24hView).FirstOrDefaultAsync();

        var alertIds = result.Response?["responseBody"]?["alertIds"]?.AsArray().Select(x => x!.GetValue<int>()).ToList() ?? new List<int>();
        result.Alerts = await LoadAlerts(db, alertIds);
    }

    return Results.Ok(result);
});

app.MapPost("/api/reset/{accountId:int}", async (int accountId) =>
{
    await using var db = NewDb();
    var summaryDeleted = await db.FRM_ACCOUNT_SUMMARY.Where(x => x.account_Id == accountId).ExecuteDeleteAsync();
    var txn24hDeleted = await db.FRM_TXN_24H.Where(x => x.account_Id == accountId).ExecuteDeleteAsync();
    return Results.Ok(new { accountId, summaryDeleted, txn24hDeleted });
});

// ---------- SQL tab: ad-hoc queries against the same local FRM_DB ----------
var savedQueriesFile = Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(webRoot)!)!, "saved-queries.json");
var savedQueriesLock = new SemaphoreSlim(1, 1);

async Task<List<SavedQuery>> ReadSavedQueries()
{
    if (!File.Exists(savedQueriesFile))
        return new List<SavedQuery>();
    return JsonSerializer.Deserialize<List<SavedQuery>>(await File.ReadAllTextAsync(savedQueriesFile)) ?? new List<SavedQuery>();
}

app.MapPost("/api/sql/run", async (SqlRunRequest request) =>
{
    var skipped = new List<string>();
    var sql = SqlForOracle(StripSqlPlusLines(request.Sql, skipped));
    if (sql.Length == 0)
        return Results.BadRequest(new { error = "Type a query first." });
    var firstWord = SqlFirstWord(sql);
    var isRead = firstWord is "SELECT" or "WITH";
    if (!isRead && !request.AllowChanges)
        return Results.BadRequest(new { error = $"'{firstWord}' changes the database. Tick \"Allow changes\" to run it." });

    await using var db = NewDb();
    var connection = (OracleConnection)db.Database.GetDbConnection();
    await connection.OpenAsync();
    var sw = Stopwatch.StartNew();
    await using var command = connection.CreateCommand();
    command.CommandText = sql;
    command.CommandTimeout = 120;

    if (!isRead)
    {
        await using var transaction = (OracleTransaction)await connection.BeginTransactionAsync();
        command.Transaction = transaction;
        await using (var enable = connection.CreateCommand())
        {
            enable.Transaction = transaction;
            enable.CommandText = "BEGIN DBMS_OUTPUT.ENABLE(NULL); END;";
            await enable.ExecuteNonQueryAsync();
        }
        var affected = await command.ExecuteNonQueryAsync();
        var output = await ReadDbmsOutput(connection, transaction);
        await transaction.CommitAsync();
        return Results.Ok(new { kind = "change", rowsAffected = affected, output, skipped, seconds = Math.Round(sw.Elapsed.TotalSeconds, 2) });
    }

    const int maxRows = 1000;
    await using var reader = (OracleDataReader)await command.ExecuteReaderAsync();
    var columns = Enumerable.Range(0, reader.FieldCount).Select(reader.GetName).ToList();
    var rows = new List<string?[]>();
    var truncated = false;
    while (await reader.ReadAsync())
    {
        if (rows.Count == maxRows) { truncated = true; break; }
        var row = new string?[reader.FieldCount];
        for (var i = 0; i < reader.FieldCount; i++)
            row[i] = SqlCellText(reader, i);
        rows.Add(row);
    }
    return Results.Ok(new { kind = "rows", columns, rows, truncated, maxRows, skipped, seconds = Math.Round(sw.Elapsed.TotalSeconds, 2) });
});

app.MapGet("/api/sql/saved", async () =>
{
    await savedQueriesLock.WaitAsync();
    try { return Results.Ok((await ReadSavedQueries()).OrderBy(q => q.Name, StringComparer.OrdinalIgnoreCase)); }
    finally { savedQueriesLock.Release(); }
});

app.MapPost("/api/sql/saved", async (SavedQuery request) =>
{
    var name = request.Name?.Trim() ?? "";
    if (name.Length == 0 || string.IsNullOrWhiteSpace(request.Sql))
        return Results.BadRequest(new { error = "Give the query a name and some SQL." });
    await savedQueriesLock.WaitAsync();
    try
    {
        var list = await ReadSavedQueries();
        var replaced = list.RemoveAll(q => string.Equals(q.Name, name, StringComparison.OrdinalIgnoreCase)) > 0;
        list.Add(new SavedQuery(name, request.Sql.Trim(), DateTime.Now));
        await File.WriteAllTextAsync(savedQueriesFile, JsonSerializer.Serialize(list, new JsonSerializerOptions { WriteIndented = true }));
        return Results.Ok(new { name, replaced });
    }
    finally { savedQueriesLock.Release(); }
});

app.MapDelete("/api/sql/saved/{name}", async (string name) =>
{
    await savedQueriesLock.WaitAsync();
    try
    {
        var list = await ReadSavedQueries();
        var removed = list.RemoveAll(q => string.Equals(q.Name, name, StringComparison.OrdinalIgnoreCase));
        await File.WriteAllTextAsync(savedQueriesFile, JsonSerializer.Serialize(list, new JsonSerializerOptions { WriteIndented = true }));
        return Results.Ok(new { removed });
    }
    finally { savedQueriesLock.Release(); }
});

Console.WriteLine($"FRM live-alert test UI: http://localhost:{port}  (database check passed: localhost:1521/FRM_DB)");
app.Run();
return 0;

// ---------- Helpers ----------

int Fail(string message)
{
    Console.ForegroundColor = ConsoleColor.Red;
    Console.WriteLine(message);
    Console.ResetColor();
    return 1;
}

static string DecryptConfig(string encPath, string key)
{
    var aesKey = SHA256.HashData(Encoding.UTF8.GetBytes(key));
    using var fs = new FileStream(encPath, FileMode.Open, FileAccess.Read, FileShare.Read);
    var iv = new byte[16];
    if (fs.Read(iv, 0, iv.Length) != iv.Length)
        throw new IOException("Failed to read the IV.");
    using var aes = Aes.Create();
    aes.Key = aesKey;
    aes.IV = iv;
    using var cs = new CryptoStream(fs, aes.CreateDecryptor(), CryptoStreamMode.Read);
    using var sr = new StreamReader(cs, Encoding.UTF8);
    return sr.ReadToEnd();
}

// Accepts EZConnect "localhost:1521/FRM_DB" (optionally "//" prefixed) or a descriptor with the same host, port and service.
static bool IsLocalFrmDb(string? dataSource)
{
    if (string.IsNullOrWhiteSpace(dataSource))
        return false;
    var ds = Regex.Replace(dataSource, @"\s+", "").ToLowerInvariant().TrimStart('/');
    if (ds is "localhost:1521/frm_db" or "127.0.0.1:1521/frm_db")
        return true;
    var host = Regex.Match(ds, @"\(host=([^)]+)\)").Groups[1].Value;
    var portValue = Regex.Match(ds, @"\(port=([^)]+)\)").Groups[1].Value;
    var service = Regex.Match(ds, @"\(service_name=([^)]+)\)").Groups[1].Value;
    var hostCount = Regex.Matches(ds, @"\(host=").Count;
    return hostCount == 1 && (host == "localhost" || host == "127.0.0.1") && portValue == "1521" && service == "frm_db";
}

string Scrub(string text)
{
    if (string.IsNullOrEmpty(text))
        return text;
    if (!string.IsNullOrEmpty(connectionString))
        text = text.Replace(connectionString, "***");
    if (!string.IsNullOrEmpty(dbPassword))
        text = text.Replace(dbPassword, "***");
    return Regex.Replace(text, @"(?i)(password|pwd)\s*=\s*[^;""]*", "$1=***");
}

static string Describe(Exception ex)
{
    var parts = new List<string>();
    for (var e = ex; e != null; e = e.InnerException)
        parts.Add(e.Message);
    return string.Join(" -> ", parts.Distinct());
}

static string FindWebRoot()
{
    foreach (var start in new[] { Directory.GetCurrentDirectory(), AppContext.BaseDirectory })
    {
        for (var dir = new DirectoryInfo(start); dir != null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, "wwwroot");
            if (File.Exists(Path.Combine(candidate, "index.html")))
                return candidate;
        }
    }
    throw new DirectoryNotFoundException("wwwroot/index.html not found; run start.ps1 from the tool folder.");
}

static async Task<(FRM_ACCOUNT_SUMMARY? summary, int txn24hCount, List<object> txn24h)> ReadAccountState(FrmDbContext db, int accountId, int take)
{
    var summary = await db.FRM_ACCOUNT_SUMMARY.AsNoTracking().FirstOrDefaultAsync(x => x.account_Id == accountId);
    var count = await db.FRM_TXN_24H.CountAsync(x => x.account_Id == accountId);
    var rows = await db.FRM_TXN_24H.AsNoTracking()
        .Where(x => x.account_Id == accountId)
        .OrderByDescending(x => x.transactionDateTime).ThenByDescending(x => x.Id)
        .Take(take)
        .Select(Txn24hView)
        .ToListAsync();
    return (summary, count, rows);
}

static async Task<List<object>> LoadActiveRules(FrmDbContext db)
{
    var today = DateOnly.FromDateTime(DateTime.Now);
    var rules = await db.FRM_RULE.AsNoTracking()
        .Where(r => r.status == RuleStatus.ACTIVE && r.isDeleted != true)
        .OrderBy(r => r.id)
        .Select(r => new { r.id, r.code, r.name, r.status, r.startDate, r.endDate, r.ruleSeverity })
        .ToListAsync();
    var ids = rules.Select(r => r.id).ToList();
    var histories = await db.FRM_RULE_HISTORY.AsNoTracking()
        .Where(h => h.frmRule_Id != null && ids.Contains(h.frmRule_Id.Value) && h.isDeleted != true)
        .Select(h => new { h.frmRule_Id, h.versionNo, h.effectiveFrom, h.startDate, h.endDate, h.jsonString, h.ruleSeverity, h.name })
        .ToListAsync();

    var result = new List<object>();
    foreach (var rule in rules)
    {
        var latest = histories.Where(h => h.frmRule_Id == rule.id)
            .OrderByDescending(h => h.versionNo).ThenByDescending(h => h.effectiveFrom)
            .FirstOrDefault();
        var leaves = latest == null ? new List<object>() : ParseLeaves(latest.jsonString);
        result.Add(new
        {
            rule.id,
            rule.code,
            name = latest?.name ?? rule.name,
            status = rule.status.ToString(),
            versionNo = latest?.versionNo,
            effectiveFrom = latest?.effectiveFrom?.ToString("yyyy-MM-dd"),
            startDate = (latest?.startDate ?? rule.startDate)?.ToString("yyyy-MM-dd"),
            endDate = (latest?.endDate ?? rule.endDate)?.ToString("yyyy-MM-dd"),
            severity = latest?.ruleSeverity.ToString() ?? rule.ruleSeverity?.ToString(),
            notLiveUntil = latest?.effectiveFrom > today ? latest.effectiveFrom?.ToString("yyyy-MM-dd") : null,
            hasHistory = latest != null,
            leaves
        });
    }
    return result;
}

// Walks the saved rule JSON for every condition leaf, whatever the tree shape.
static List<object> ParseLeaves(string json)
{
    var leaves = new List<object>();
    JsonNode? root;
    try { root = JsonNode.Parse(json); } catch { return leaves; }

    void Walk(JsonNode? node)
    {
        if (node is JsonObject obj)
        {
            if (obj["function"] is JsonValue fn && fn.TryGetValue<string>(out var function) && !string.IsNullOrEmpty(function))
            {
                var parameters = new Dictionary<string, string?>();
                if (obj["parameters"] is JsonArray ps)
                    foreach (var p in ps.OfType<JsonObject>())
                        if (p["name"]?.ToString() is { } name)
                            parameters[name] = p["value"]?.ToString();
                leaves.Add(new
                {
                    function,
                    relation = obj["relation"]?.ToString(),
                    value = obj["value"]?.ToString(),
                    parameters,
                    isLive = FrmLiveFunctions.LiveRuleTable.Any(e => e.Key == function)
                });
            }
            foreach (var child in obj)
                Walk(child.Value);
        }
        else if (node is JsonArray arr)
        {
            foreach (var item in arr)
                Walk(item);
        }
    }
    Walk(root);
    return leaves;
}

// Uses FRM's own router (Classify, LiveRuleTable, SelectRules) to show which rules this transaction starts.
static object DescribeRouting(LiveTransactionRequestDto transaction, IReadOnlyList<LiveRule> liveRules)
{
    var txnClass = FrmLiveFunctions.Classify(transaction);
    var selection = FrmLiveFunctions.SelectRules(transaction, liveRules);
    var selectedIds = selection.Rules.Select(r => r.RuleId).ToHashSet();
    var amount = transaction.amount!.Value;

    return new
    {
        txnClass = txnClass.ToString(),
        rulesActive = liveRules.Count,
        rulesSelected = selection.Rules.Count,
        rules = liveRules.Select(rule => new
        {
            ruleId = rule.RuleId,
            name = rule.Name,
            versionNo = rule.VersionNo,
            severity = rule.RuleSeverity == null ? null : ((AlertSeverity)rule.RuleSeverity.Value).ToString(),
            selected = selectedIds.Contains(rule.RuleId),
            leaves = rule.Leaves.Select(leaf =>
            {
                var entry = leaf.function == null ? null : FrmLiveFunctions.LiveRuleTable.FirstOrDefault(e => e.Key == leaf.function);
                var triggerMatches = entry?.Trigger.Matches(txnClass) ?? false;
                string? amountCheck = null;
                var amountOk = true;
                if (entry?.IncomingAmount != null)
                {
                    var raw = leaf.parameters?.FirstOrDefault(p => p.name == entry.IncomingAmount.Parameter)?.value;
                    var limit = decimal.TryParse(raw, out var v) ? v : 0;
                    amountOk = entry.IncomingAmount.IsBelow ? amount < limit : amount >= limit;
                    amountCheck = $"amount {amount} {(entry.IncomingAmount.IsBelow ? "<" : ">=")} {entry.IncomingAmount.Parameter} {limit}: {(amountOk ? "yes" : "no")}";
                }
                return new
                {
                    function = leaf.function,
                    trigger = entry?.Trigger.Name,
                    triggerMatches,
                    amountCheck,
                    runs = entry != null && triggerMatches && amountOk,
                    relation = leaf.relation,
                    value = leaf.value,
                    parameters = leaf.parameters?.Where(p => p.name != null).ToDictionary(p => p.name!, p => p.value)
                };
            })
        })
    };
}

static async Task<List<object>> LoadAlerts(FrmDbContext db, List<int> alertIds)
{
    if (alertIds.Count == 0)
        return new List<object>();
    var alerts = await db.FRM_ALERTS.AsNoTracking()
        .Where(a => alertIds.Contains(a.id))
        .Select(a => new
        {
            a.id,
            a.rule_Id,
            ruleCode = db.FRM_RULE.Where(r => r.id == a.rule_Id).Select(r => r.code).FirstOrDefault(),
            ruleName = db.FRM_RULE.Where(r => r.id == a.rule_Id).Select(r => r.name).FirstOrDefault(),
            a.versionNo,
            a.alertValue,
            a.thresholdValue,
            a.assignee_Id,
            assigneeUserName = db.USER.Where(u => u.id == a.assignee_Id).Select(u => u.userName).FirstOrDefault(),
            status = a.status,
            severity = a.alertSeverity,
            a.account_Id,
            a.branch_Id,
            a.createdAt
        })
        .ToListAsync();
    var evidence = await db.FRM_ALERT_GENERATED_FOR_DATA.AsNoTracking()
        .Where(e => e.alert_Id != null && alertIds.Contains(e.alert_Id.Value))
        .OrderBy(e => e.id)
        .Select(e => new { e.id, e.alert_Id, e.sourceRecordId, e.sourceType, e.entityId, e.evaluationDate, e.additionalData })
        .ToListAsync();

    return alerts.OrderBy(a => a.id).Select(a => (object)new
    {
        a.id,
        a.rule_Id,
        a.ruleCode,
        a.ruleName,
        a.versionNo,
        a.alertValue,
        a.thresholdValue,
        a.assignee_Id,
        a.assigneeUserName,
        status = a.status?.ToString(),
        severity = a.severity?.ToString(),
        a.account_Id,
        a.branch_Id,
        a.createdAt,
        evidence = evidence.Where(e => e.alert_Id == a.id).Select(e => new
        {
            e.id,
            e.sourceRecordId,
            e.sourceType,
            e.entityId,
            evaluationDate = e.evaluationDate.ToString("yyyy-MM-dd"),
            additionalData = TryParse(e.additionalData)
        })
    }).ToList();
}

static JsonNode? TryParse(string? json)
{
    if (string.IsNullOrEmpty(json))
        return null;
    try { return JsonNode.Parse(json); } catch { return JsonValue.Create(json); }
}

partial class Program
{
    static readonly System.Linq.Expressions.Expression<Func<FRM_TXN_24H, object>> Txn24hView = x => new
    {
        x.Id,
        x.account_Id,
        x.customer_Id,
        x.transactionDateTime,
        x.amount,
        x.type,
        x.modeOfTransaction,
        x.channel,
        x.category,
        x.counterpartyKey,
        x.flags
    };
}

record ProduceRequest(int? BranchId);

partial class Program
{
    // One job run at a time: the console capture is process-wide.
    static readonly SemaphoreSlim JobRunLock = new(1, 1);
}

sealed class ToolDbContextFactory(Func<FrmDbContext> create) : IDbContextFactory<FrmDbContext>
{
    public FrmDbContext CreateDbContext() => create();
}

sealed class TeeWriter(TextWriter first, TextWriter second) : TextWriter
{
    public override Encoding Encoding => first.Encoding;
    public override void Write(char value) { first.Write(value); second.Write(value); }
    public override void Write(string? value) { first.Write(value); second.Write(value); }
    public override void WriteLine(string? value) { first.WriteLine(value); second.WriteLine(value); }
}

// The jobs only read CancellationToken from the Quartz context; every other member is unused here.
public class JobContextProxy : System.Reflection.DispatchProxy
{
    public static Quartz.IJobExecutionContext Create() => Create<Quartz.IJobExecutionContext, JobContextProxy>();

    protected override object? Invoke(System.Reflection.MethodInfo? targetMethod, object?[]? args) =>
        targetMethod?.Name == "get_CancellationToken"
            ? CancellationToken.None
            : throw new NotSupportedException($"IJobExecutionContext.{targetMethod?.Name} is not available in the test tool");
}

record DeleteAllRequest(string? Confirm);
record JobRunRequest(string? RunAt);

record SqlRunRequest(string? Sql, bool AllowChanges);

record SavedQuery(string? Name, string? Sql, DateTime? SavedAt);

partial class Program
{
    static readonly Regex SqlLeadingComments = new(@"^(\s+|--[^\n]*(\n|$)|/\*.*?\*/)+", RegexOptions.Singleline);

    static string SqlFirstWord(string sql)
    {
        var body = SqlLeadingComments.Replace(sql, "");
        var match = Regex.Match(body, @"^[A-Za-z]+");
        return match.Success ? match.Value.ToUpperInvariant() : "";
    }

    // Oracle rejects a trailing ';' on plain SQL (ORA-00933/ORA-00911) but a PL/SQL block needs its final ';'.
    static readonly HashSet<string> SqlPlusCommands = new(StringComparer.OrdinalIgnoreCase)
    {
        "SET", "PROMPT", "SPOOL", "WHENEVER", "SHOW", "DEFINE", "UNDEFINE", "COLUMN", "COL", "CLEAR",
        "TTITLE", "BTITLE", "BREAK", "COMPUTE", "PAUSE", "TIMING", "REM", "REMARK"
    };

    // SQL*Plus client commands (SET SERVEROUTPUT ON, PROMPT ...) are never sent to the database by SQL*Plus itself;
    // Oracle rejects them with ORA-00922. Only lines before the statement starts are dropped, because inside the
    // statement a line can legitimately start with SET (UPDATE ... SET).
    static string StripSqlPlusLines(string? sql, List<string> skipped)
    {
        var lines = (sql ?? "").Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
        var start = 0;
        for (; start < lines.Length; start++)
        {
            var line = lines[start].Trim();
            if (line.Length == 0 || line.StartsWith("--"))
                continue;
            var word = Regex.Match(line, @"^[A-Za-z]+").Value;
            if (!SqlPlusCommands.Contains(word))
                break;
            skipped.Add(line);
            lines[start] = "";
        }
        return string.Join("\n", lines);
    }

    static string SqlForOracle(string? sql)
    {
        // Oracle's PL/SQL parser fails on CR characters sent from Windows text (PLS-00103), so send LF only.
        var text = (sql ?? "").Replace("\r\n", "\n").Replace('\r', '\n').Trim();
        text = Regex.Replace(text, @"\n\s*/\s*$", "").Trim();
        if (SqlFirstWord(text) is "BEGIN" or "DECLARE")
            return text;
        return text.TrimEnd(';', ' ', '\t', '\r', '\n');
    }

    static async Task<List<string>> ReadDbmsOutput(OracleConnection connection, OracleTransaction transaction)
    {
        var lines = new List<string>();
        await using var get = connection.CreateCommand();
        get.Transaction = transaction;
        get.CommandText = "BEGIN DBMS_OUTPUT.GET_LINE(:line, :status); END;";
        var line = get.Parameters.Add("line", OracleDbType.Varchar2, 32767, null, System.Data.ParameterDirection.Output);
        var status = get.Parameters.Add("status", OracleDbType.Int32, System.Data.ParameterDirection.Output);
        while (lines.Count < 20000)
        {
            await get.ExecuteNonQueryAsync();
            if (status.Value?.ToString() != "0")
                break;
            var value = line.Value as Oracle.ManagedDataAccess.Types.OracleString?;
            lines.Add(value is { IsNull: false } v ? v.Value : "");
        }
        return lines;
    }

    static string? SqlCellText(OracleDataReader reader, int i)
    {
        if (reader.IsDBNull(i))
            return null;
        try
        {
            return reader.GetValue(i) switch
            {
                DateTime d => d.TimeOfDay == TimeSpan.Zero ? d.ToString("yyyy-MM-dd") : d.ToString("yyyy-MM-dd HH:mm:ss"),
                byte[] b => $"({b.Length} bytes)",
                IFormattable f => f.ToString(null, System.Globalization.CultureInfo.InvariantCulture),
                var v => v.ToString()
            };
        }
        catch (Exception)
        {
            // NUMBER values wider than .NET decimal throw on GetValue.
            return reader.GetOracleValue(i)?.ToString();
        }
    }
}

record SendRequest(JsonObject? Transaction, string? FrmBaseUrl, bool UpdateSummary, bool IsResend);

class SendResult
{
    public string RequestJson { get; set; } = "";
    public bool UpdateSummaryRequested { get; set; }
    public bool IsResend { get; set; }
    public object? Routing { get; set; }
    public FRM_ACCOUNT_SUMMARY? SummaryBefore { get; set; }
    public FRM_ACCOUNT_SUMMARY? SummaryAfter { get; set; }
    public int Txn24hCountBefore { get; set; }
    public int Txn24hCountAfter { get; set; }
    public object? Txn24hRowForThisTxn { get; set; }
    public int NewestAlertIdBefore { get; set; }
    public int? ResponseStatus { get; set; }
    public string? ResponseText { get; set; }
    public JsonNode? Response { get; set; }
    public double CallMilliseconds { get; set; }
    public bool SummaryUpdateRan { get; set; }
    public int? SummaryRowsWritten { get; set; }
    public List<object> Alerts { get; set; } = new();
    public List<string> Errors { get; set; } = new();
}
