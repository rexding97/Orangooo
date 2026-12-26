package main

import (
	"bufio"
	"context"
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	defaultDataDir = "./data"
	defaultAddr    = "127.0.0.1:50009"
)

func defaultListenAddr() string {
	if v := strings.TrimSpace(os.Getenv("LEDGERD_ADDR")); v != "" {
		return v
	}
	return defaultAddr
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "ledgerd: "+err.Error())
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprint(os.Stderr, `usage: ledgerd <command> [flags]

commands:
  serve [--addr 127.0.0.1:50009] [--ai-env ai.env] [--plan plan.json]
  user add --username U --display NAME --ledger LEDGER [--password-stdin]
  user list
  user passwd --username U [--password-stdin]
  user rename --username U --display NAME
  user tier --username U --tier TIER
  user delete --username U --confirm U
  invite add [--uses N] [--days D] [--tier TIER] [--note TEXT]
  invite list
  invite revoke CODE
  token list [--username U]
  token revoke <id>
  backup <dir>
  restore <dir> [--force]
  category import-preset --username U --dir DIR [--dry-run]
  tag import-preset --username U --dir DIR [--dry-run]

Environment:
  LEDGERD_DATA    data directory (default `+defaultDataDir+`)
  LEDGERD_ADDR    listen address (default `+defaultAddr+`)
  LEDGERD_AI_ENV  AI config file (default ai.env)
  DEEPSEEK_API_KEY / DEEPSEEK_BASE_URL / DEEPSEEK_MODEL / DEEPSEEK_THINKING  override AI config

Global/common flag:
  --data <dir>   data directory (default $LEDGERD_DATA or `+defaultDataDir+`)
`)
}

func run(args []string) error {
	dataDir, rest, err := extractDataFlag(args)
	if err != nil {
		return err
	}
	if len(rest) == 0 {
		usage()
		return errors.New("command required")
	}
	switch rest[0] {
	case "serve":
		return cmdServe(rest[1:], dataDir)
	case "user":
		return cmdUser(rest[1:], dataDir)
	case "token":
		return cmdToken(rest[1:], dataDir)
	case "invite":
		return cmdInvite(rest[1:], dataDir)
	case "backup":
		return cmdBackup(rest[1:], dataDir)
	case "restore":
		return cmdRestore(rest[1:], dataDir)
	case "category":
		return cmdCategory(rest[1:], dataDir)
	case "tag":
		return cmdTag(rest[1:], dataDir)
	case "help", "-h", "--help":
		usage()
		return nil
	default:
		usage()
		return fmt.Errorf("unknown command %q", rest[0])
	}
}

// extractDataFlag pulls --data out of any position in the arguments.
func extractDataFlag(args []string) (string, []string, error) {
	dataDir := os.Getenv("LEDGERD_DATA")
	if dataDir == "" {
		dataDir = defaultDataDir
	}
	rest := make([]string, 0, len(args))
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--data" {
			if i+1 >= len(args) {
				return "", nil, errors.New("--data requires a value")
			}
			i++
			dataDir = args[i]
			continue
		}
		if strings.HasPrefix(arg, "--data=") {
			dataDir = strings.TrimPrefix(arg, "--data=")
			continue
		}
		rest = append(rest, arg)
	}
	if strings.TrimSpace(dataDir) == "" {
		return "", nil, errors.New("--data must not be empty")
	}
	return dataDir, rest, nil
}

func newFlagSet(name string) *flag.FlagSet {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	return fs
}

func cmdServe(args []string, dataDir string) error {
	fs := newFlagSet("serve")
	addr := fs.String("addr", defaultListenAddr(), "listen address")
	aiEnv := fs.String("ai-env", defaultAIEnvPath(), "path to ai.env (DEEPSEEK_API_KEY, DEEPSEEK_BASE_URL, DEEPSEEK_MODEL)")
	planFile := fs.String("plan", os.Getenv("LEDGERD_PLAN_FILE"), "path to plan.json (user tiers and quotas); empty means no limits")
	closed := fs.Bool("closed-registration", os.Getenv("LEDGERD_CLOSED_REGISTRATION") == "1", "reject self-registration; create accounts with `user add`")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %v", fs.Args())
	}
	// 等级文件写错了就不启动：带着错的额度对外服务比不服务更糟。
	plan, err := loadPlan(*planFile)
	if err != nil {
		return err
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()

	logger := log.New(os.Stderr, "", 0)
	aiCfg, aiErr := loadAIConfig(*aiEnv)
	if aiErr != nil {
		// 配置文件读不了时仅禁用 AI 识别，不影响同步等其它接口。
		logger.Printf("time=%s msg=ai_config_error err=%q", time.Now().UTC().Format(time.RFC3339Nano), aiErr.Error())
		aiCfg = AIConfig{BaseURL: defaultDeepSeekBaseURL, Model: defaultDeepSeekModel}
	}
	// Docker/自托管也可以不挂载 ai.env，直接用环境变量配置。
	if v := strings.TrimSpace(os.Getenv("DEEPSEEK_API_KEY")); v != "" {
		aiCfg.APIKey = v
	}
	if v := strings.TrimSpace(os.Getenv("DEEPSEEK_BASE_URL")); v != "" {
		aiCfg.BaseURL = v
	}
	if v := strings.TrimSpace(os.Getenv("DEEPSEEK_MODEL")); v != "" {
		aiCfg.Model = v
	}
	if v := strings.TrimSpace(os.Getenv("DEEPSEEK_THINKING")); v != "" {
		aiCfg.Thinking = normalizeThinking(v)
	}
	var aiService *AIService
	if aiCfg.Enabled() {
		aiService = newAIService(aiCfg, execOCR{bin: resolveOCRBin()}, newDeepSeekChat(aiCfg))
	} else {
		aiService = newAIService(aiCfg, nil, nil)
	}
	var opts []apiOption
	if *closed {
		opts = append(opts, withClosedRegistration())
	}
	srv := &http.Server{
		Addr:              *addr,
		Handler:           newAPIHandlerWithPlan(store, logger, aiService, plan, opts...),
		ReadHeaderTimeout: 10 * time.Second,
	}
	errCh := make(chan error, 1)
	go func() {
		logger.Printf("time=%s msg=started version=%s addr=%s data=%s ai_configured=%t",
			time.Now().UTC().Format(time.RFC3339Nano), Version, *addr, dataDir, aiCfg.Enabled())
		errCh <- srv.ListenAndServe()
	}()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	select {
	case err := <-errCh:
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			return err
		}
		return nil
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := srv.Shutdown(shutdownCtx); err != nil && !errors.Is(err, http.ErrServerClosed) {
			return err
		}
		return nil
	}
}

func cmdUser(args []string, dataDir string) error {
	if len(args) == 0 {
		return errors.New("usage: ledgerd user <add|list|passwd|rename|tier|delete>")
	}
	switch args[0] {
	case "add":
		return cmdUserAdd(args[1:], dataDir)
	case "list":
		return cmdUserList(dataDir)
	case "passwd":
		return cmdUserPasswd(args[1:], dataDir)
	case "rename":
		return cmdUserRename(args[1:], dataDir)
	case "tier":
		return cmdUserTier(args[1:], dataDir)
	case "delete":
		return cmdUserDelete(args[1:], dataDir)
	default:
		return fmt.Errorf("unknown user subcommand %q", args[0])
	}
}

func cmdUserAdd(args []string, dataDir string) error {
	fs := newFlagSet("user add")
	username := fs.String("username", "", "login username")
	display := fs.String("display", "", "display name shown to the partner")
	ledgerName := fs.String("ledger", "home", "ledger name")
	passwordStdin := fs.Bool("password-stdin", false, "read password from the first line of stdin")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return fmt.Errorf("unexpected arguments: %v", fs.Args())
	}
	if strings.TrimSpace(*username) == "" || strings.TrimSpace(*display) == "" {
		return errors.New("--username and --display are required")
	}
	password, err := readNewPassword(*passwordStdin, "密码")
	if err != nil {
		return err
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	user, ledger, err := store.AddUser(*username, *display, *ledgerName, password)
	if err != nil {
		return err
	}
	fmt.Printf("created user %s (display: %s) uuid=%s member_uuid=%s ledger=%s (%s)\n",
		user.Username, user.Display, user.UUID, user.MemberUUID, ledger.Name, ledger.UUID)
	return nil
}

func cmdUserList(dataDir string) error {
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	users, err := store.ListUsers()
	if err != nil {
		return err
	}
	fmt.Println("USERNAME\tDISPLAY\tUUID\tMEMBER_UUID\tLEDGER\tCREATED_AT\tTIER")
	for _, u := range users {
		fmt.Printf("%s\t%s\t%s\t%s\t%s\t%s\t%s\n",
			u.Username, u.Display, u.UUID, u.MemberUUID, u.LedgerName, u.CreatedAt, u.Tier)
	}
	return nil
}

// cmdUserTier 改一个用户的等级。等级名要和等级文件里的一致；留空表示回到默认等级。
func cmdUserTier(args []string, dataDir string) error {
	fs := newFlagSet("user tier")
	username := fs.String("username", "", "login username")
	tier := fs.String("tier", "", "tier key from plan.json; empty resets to the default tier")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 || strings.TrimSpace(*username) == "" {
		return errors.New("usage: ledgerd user tier --username U --tier TIER")
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	if err := store.SetUserTier(*username, strings.TrimSpace(*tier)); err != nil {
		return err
	}
	fmt.Printf("user %s tier=%q\n", strings.TrimSpace(*username), strings.TrimSpace(*tier))
	return nil
}

// cmdUserDelete 注销一个账号，不能恢复，所以要把用户名写两遍。
func cmdUserDelete(args []string, dataDir string) error {
	fs := newFlagSet("user delete")
	username := fs.String("username", "", "login username")
	confirm := fs.String("confirm", "", "type the username again")
	if err := fs.Parse(args); err != nil {
		return err
	}
	name := strings.TrimSpace(*username)
	if name == "" || strings.TrimSpace(*confirm) != name || fs.NArg() > 0 {
		return errors.New("usage: ledgerd user delete --username U --confirm U  (permanently deletes the account and ledgers only it uses)")
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	res, err := store.DeleteUser(name)
	if err != nil {
		return err
	}
	fmt.Printf("deleted %s: %d ledgers and %d images removed, left %d shared ledgers\n", name, res.Ledgers, res.Images, res.Left)
	if res.ImageErrors > 0 {
		return fmt.Errorf("%d image files could not be removed", res.ImageErrors)
	}
	return nil
}

func cmdUserPasswd(args []string, dataDir string) error {
	fs := newFlagSet("user passwd")
	username := fs.String("username", "", "login username")
	passwordStdin := fs.Bool("password-stdin", false, "read password from the first line of stdin")
	if err := fs.Parse(args); err != nil {
		return err
	}
	name := strings.TrimSpace(*username)
	if name == "" && fs.NArg() == 1 {
		name = strings.TrimSpace(fs.Arg(0))
	}
	if name == "" || fs.NArg() > 1 {
		return errors.New("usage: ledgerd user passwd --username U [--password-stdin]")
	}
	password, err := readNewPassword(*passwordStdin, "新密码")
	if err != nil {
		return err
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	if err := store.SetPassword(name, password); err != nil {
		return err
	}
	fmt.Printf("password updated for %s\n", name)
	return nil
}

func cmdUserRename(args []string, dataDir string) error {
	fs := newFlagSet("user rename")
	username := fs.String("username", "", "login username")
	display := fs.String("display", "", "new display name")
	if err := fs.Parse(args); err != nil {
		return err
	}
	name := strings.TrimSpace(*username)
	disp := strings.TrimSpace(*display)
	if rest := fs.Args(); len(rest) > 0 {
		if name == "" {
			name = strings.TrimSpace(rest[0])
		}
		if disp == "" && len(rest) > 1 {
			disp = strings.TrimSpace(rest[1])
		}
	}
	if name == "" || disp == "" {
		return errors.New("usage: ledgerd user rename --username U --display NAME")
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	user, ledger, err := store.RenameUser(name, disp)
	if err != nil {
		return err
	}
	fmt.Printf("renamed user %s display=%q member_uuid=%s ledger=%s\n",
		user.Username, user.Display, user.MemberUUID, ledger.Name)
	return nil
}

// cmdInvite 管理注册邀请码（等级文件里 require_invite 为 true 时才用得上）。
func cmdInvite(args []string, dataDir string) error {
	if len(args) == 0 {
		return errors.New("usage: ledgerd invite <add|list|revoke>")
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	switch args[0] {
	case "add":
		fs := newFlagSet("invite add")
		uses := fs.Int("uses", 1, "how many accounts may register with this code")
		days := fs.Int("days", 0, "expire after this many days; 0 means never")
		tier := fs.String("tier", "", "tier for accounts registered with this code; empty means the default tier")
		note := fs.String("note", "", "a note for yourself, e.g. who it is for")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		if fs.NArg() != 0 {
			return fmt.Errorf("unexpected arguments: %v", fs.Args())
		}
		inv, err := store.AddRegisterInvite(*uses, *days, *tier, *note)
		if err != nil {
			return err
		}
		fmt.Printf("invite %s uses=%d expires=%q tier=%q note=%q\n", inv.Code, inv.MaxUses, inv.ExpiresAt, inv.Tier, inv.Note)
		return nil
	case "list":
		list, err := store.ListRegisterInvites()
		if err != nil {
			return err
		}
		fmt.Println("CODE\tUSED\tTIER\tEXPIRES_AT\tCREATED_AT\tNOTE")
		for _, inv := range list {
			fmt.Printf("%s\t%d/%d\t%s\t%s\t%s\t%s\n", inv.Code, inv.Used, inv.MaxUses, inv.Tier, inv.ExpiresAt, inv.CreatedAt, inv.Note)
		}
		return nil
	case "revoke":
		if len(args) != 2 {
			return errors.New("usage: ledgerd invite revoke CODE")
		}
		if err := store.RevokeRegisterInvite(args[1]); err != nil {
			return err
		}
		fmt.Printf("invite %s revoked\n", normalizeInvite(args[1]))
		return nil
	default:
		return fmt.Errorf("unknown invite subcommand %q", args[0])
	}
}

func cmdToken(args []string, dataDir string) error {
	if len(args) == 0 {
		return errors.New("usage: ledgerd token <list|revoke>")
	}
	switch args[0] {
	case "list":
		fs := newFlagSet("token list")
		username := fs.String("username", "", "only list tokens for this username")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		store, err := openStore(dataDir)
		if err != nil {
			return err
		}
		defer store.Close()
		tokens, err := store.ListTokens(*username)
		if err != nil {
			return err
		}
		fmt.Println("ID\tUSERNAME\tDEVICE_ID\tDEVICE_NAME\tCREATED_AT\tLAST_SEEN")
		for _, t := range tokens {
			fmt.Printf("%d\t%s\t%s\t%s\t%s\t%s\n",
				t.ID, t.Username, t.DeviceID, t.DeviceName, t.CreatedAt, t.LastSeen)
		}
		return nil
	case "revoke":
		fs := newFlagSet("token revoke")
		idFlag := fs.Int64("id", 0, "token id from 'token list'")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		id := *idFlag
		if id == 0 && fs.NArg() == 1 {
			parsed, err := parsePositiveInt64(fs.Arg(0))
			if err != nil {
				return err
			}
			id = parsed
		}
		if id <= 0 {
			return errors.New("usage: ledgerd token revoke <id>")
		}
		store, err := openStore(dataDir)
		if err != nil {
			return err
		}
		defer store.Close()
		found, err := store.RevokeToken(id)
		if err != nil {
			return err
		}
		if !found {
			return fmt.Errorf("token %d not found", id)
		}
		fmt.Printf("revoked token %d\n", id)
		return nil
	default:
		return fmt.Errorf("unknown token subcommand %q", args[0])
	}
}

func parsePositiveInt64(s string) (int64, error) {
	var id int64
	if _, err := fmt.Sscanf(strings.TrimSpace(s), "%d", &id); err != nil || id <= 0 {
		return 0, fmt.Errorf("invalid id %q", s)
	}
	return id, nil
}

func cmdBackup(args []string, dataDir string) error {
	if len(args) != 1 || strings.TrimSpace(args[0]) == "" {
		return errors.New("usage: ledgerd backup <dir>")
	}
	store, err := openStore(dataDir)
	if err != nil {
		return err
	}
	defer store.Close()
	stats, err := store.BackupTo(args[0])
	if err != nil {
		return err
	}
	fmt.Printf("backup written: %s (blobs files: %d)\n", stats.DBPath, stats.BlobFiles)
	return nil
}

func cmdRestore(args []string, dataDir string) error {
	force := false
	var backupDir string
	for _, arg := range args {
		if arg == "--force" {
			force = true
			continue
		}
		if strings.HasPrefix(arg, "-") {
			return fmt.Errorf("unknown flag %q", arg)
		}
		if backupDir != "" {
			return errors.New("usage: ledgerd restore <backup-dir> [--force]")
		}
		backupDir = arg
	}
	if strings.TrimSpace(backupDir) == "" {
		return errors.New("usage: ledgerd restore <backup-dir> [--force]")
	}
	backupDir, err := filepath.Abs(backupDir)
	if err != nil {
		return err
	}
	backupDB := filepath.Join(backupDir, "ledger.db")
	if info, err := os.Stat(backupDB); err != nil || info.IsDir() {
		return fmt.Errorf("backup database not found: %s", backupDB)
	}
	absData, err := filepath.Abs(dataDir)
	if err != nil {
		return err
	}
	if absData == backupDir || strings.HasPrefix(absData+string(os.PathSeparator), backupDir+string(os.PathSeparator)) {
		return errors.New("data directory must not be inside the backup directory")
	}
	dbPath := filepath.Join(absData, "ledger.db")
	if _, err := os.Stat(dbPath); err == nil && !force {
		return errors.New("target data directory already has ledger.db; stop ledgerd first and pass --force to overwrite")
	}
	if err := os.MkdirAll(absData, 0o755); err != nil {
		return err
	}
	// Copy DB to a temp file and verify integrity before replacing the live file.
	tmpDB := filepath.Join(absData, ".ledger.db.restore-"+newUUID())
	if err := copyFileMode(backupDB, tmpDB, 0o600); err != nil {
		return fmt.Errorf("copy backup database: %w", err)
	}
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpDB)
		}
	}()
	verifyDB, err := sql.Open("sqlite", tmpDB)
	if err != nil {
		return fmt.Errorf("open backup database: %w", err)
	}
	var integrity string
	err = verifyDB.QueryRow("PRAGMA integrity_check").Scan(&integrity)
	_ = verifyDB.Close()
	if err != nil || strings.TrimSpace(integrity) != "ok" {
		return fmt.Errorf("backup database integrity check failed: %v (%s)", err, integrity)
	}
	// Copy blobs (merge if force; extra old blobs are harmless and cleaned by future GC).
	srcBlobs := filepath.Join(backupDir, "blobs")
	if info, err := os.Stat(srcBlobs); err == nil && info.IsDir() {
		if err := copyDirTree(srcBlobs, filepath.Join(absData, "blobs")); err != nil {
			return fmt.Errorf("copy backup blobs: %w", err)
		}
	}
	// Drop stale SQLite WAL/SHM sidecar files before replacing the database.
	for _, suffix := range []string{"-wal", "-shm"} {
		_ = os.Remove(dbPath + suffix)
	}
	if err := os.Rename(tmpDB, dbPath); err != nil {
		if force {
			_ = os.Remove(dbPath)
			if err2 := os.Rename(tmpDB, dbPath); err2 != nil {
				return fmt.Errorf("activate restored database: %w", err2)
			}
		} else {
			return fmt.Errorf("activate restored database: %w", err)
		}
	}
	cleanupTmp = false
	restored, err := openStore(absData)
	if err != nil {
		return fmt.Errorf("open restored database: %w", err)
	}
	defer restored.Close()
	if err := restored.NewEpoch(); err != nil {
		return fmt.Errorf("mark database as restored: %w", err)
	}
	fmt.Printf("restore complete: %s\n", dbPath)
	return nil
}

func copyFileMode(src, dst string, mode os.FileMode) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		return err
	}
	return out.Close()
}

func copyDirTree(src, dst string) error {
	return filepath.WalkDir(src, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		return copyFileMode(path, target, 0o644)
	})
}

func readNewPassword(fromStdin bool, label string) (string, error) {
	if fromStdin {
		line, err := readLine(bufio.NewReader(os.Stdin))
		if err != nil {
			return "", fmt.Errorf("read password: %w", err)
		}
		if line == "" {
			return "", errors.New("密码不能为空")
		}
		return line, nil
	}
	first, err := readSecret(label + ": ")
	if err != nil {
		return "", err
	}
	if first == "" {
		return "", errors.New("密码不能为空")
	}
	second, err := readSecret("再输入一次" + label + ": ")
	if err != nil {
		return "", err
	}
	if first != second {
		return "", errors.New("两次输入不一致")
	}
	return first, nil
}

func readLine(reader *bufio.Reader) (string, error) {
	line, err := reader.ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	if err != nil && line == "" {
		return "", err
	}
	return strings.TrimRight(line, "\r\n"), nil
}

// readSecret reads one line without echoing it when stdin is a terminal.
func readSecret(prompt string) (string, error) {
	fmt.Fprint(os.Stderr, prompt)
	if fi, err := os.Stdin.Stat(); err == nil && fi.Mode()&os.ModeCharDevice != 0 {
		disable := exec.Command("stty", "-echo")
		disable.Stdin = os.Stdin
		if err := disable.Run(); err == nil {
			defer func() {
				restore := exec.Command("stty", "echo")
				restore.Stdin = os.Stdin
				_ = restore.Run()
				fmt.Fprintln(os.Stderr)
			}()
		}
	}
	line, err := readLine(bufio.NewReader(os.Stdin))
	if err != nil {
		return "", err
	}
	return line, nil
}
