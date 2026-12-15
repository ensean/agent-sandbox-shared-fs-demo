// EFS / S3 Files 双挂载演示页（Go 版，接口与 app/server.py 一致）。
//
// 部署在 Agent EC2 上，只经 CloudFront VPC origin 对外；监听 0.0.0.0:8080（安全组只放 CloudFront）。
//   - /ttyd/  反向代理到 EC2 上的 ttyd（127.0.0.1:7681，受限 demo 用户），含 WebSocket
//   - /api/exec 等：Code Interpreter 沙箱命令行（每条命令一次 executeCommand）
//   - /api/agent/*：Agent 报表 demo（CSV → 大模型写 Python → 沙箱生成 HTML 报表）
package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"embed"
	"encoding/hex"
	"encoding/json"
	"flag"
	"io/fs"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/bedrockagentcore"
	"github.com/aws/aws-sdk-go-v2/service/bedrockruntime"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/ssm"
)

//go:embed web/*.html
var webFS embed.FS

type Config struct {
	Region        string `json:"region"`
	CIID          string `json:"ci_id"`
	EFSAPArn      string `json:"efs_ap_arn"`
	EFSFSArn      string `json:"efs_fs_arn"`
	S3FAPArn      string `json:"s3f_ap_arn"`
	S3FFSArn      string `json:"s3f_fs_arn"`
	S3FBucket     string `json:"s3f_bucket"`
	S3FPrefix     string `json:"s3f_prefix"`
	PasswordParam string `json:"password_param"`
	ModelID       string `json:"model_id"`
}

const cookieName = "efsdemo"

type App struct {
	cfg      Config
	ci       *bedrockagentcore.Client
	s3       *s3.Client
	bedrock  *bedrockruntime.Client
	password string
	secret   []byte
	sandbox  *Sandbox
	agent    *Agent
	ttyd     *httputil.ReverseProxy
	static   fs.FS
}

func main() {
	cfgPath := flag.String("config", "config.json", "path to config.json")
	flag.Parse()

	raw, err := os.ReadFile(*cfgPath)
	if err != nil {
		log.Fatalf("read config: %v", err)
	}
	var cfg Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		log.Fatalf("parse config: %v", err)
	}

	ctx := context.Background()
	opts := []func(*awsconfig.LoadOptions) error{awsconfig.WithRegion(cfg.Region)}
	if p := os.Getenv("AWS_PROFILE_NAME"); p != "" {
		opts = append(opts, awsconfig.WithSharedConfigProfile(p))
	}
	awsCfg, err := awsconfig.LoadDefaultConfig(ctx, opts...)
	if err != nil {
		log.Fatalf("aws config: %v", err)
	}

	password := os.Getenv("DEMO_PASSWORD")
	if password == "" {
		out, err := ssm.NewFromConfig(awsCfg).GetParameter(ctx, &ssm.GetParameterInput{
			Name: aws.String(cfg.PasswordParam), WithDecryption: aws.Bool(true)})
		if err != nil {
			log.Fatalf("read password from SSM: %v", err)
		}
		password = aws.ToString(out.Parameter.Value)
	}

	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		log.Fatal(err)
	}

	upstream := os.Getenv("TTYD_UPSTREAM")
	if upstream == "" {
		upstream = "http://127.0.0.1:7681"
	}
	tu, err := url.Parse(upstream)
	if err != nil {
		log.Fatalf("TTYD_UPSTREAM: %v", err)
	}
	proxy := httputil.NewSingleHostReverseProxy(tu) // 原生支持 WebSocket Upgrade
	base := proxy.Director
	proxy.Director = func(r *http.Request) {
		base(r)
		r.Host = tu.Host
		r.Header.Del("Cookie") // 不把站点登录 cookie 转给 ttyd
	}

	static, _ := fs.Sub(webFS, "web")
	ci := bedrockagentcore.NewFromConfig(awsCfg)
	app := &App{
		cfg: cfg, ci: ci, s3: s3.NewFromConfig(awsCfg), bedrock: bedrockruntime.NewFromConfig(awsCfg),
		password: password, secret: secret, ttyd: proxy, static: static,
	}
	app.sandbox = NewSandbox(ci, cfg)
	modelID := os.Getenv("MODEL_ID")
	if modelID == "" {
		modelID = cfg.ModelID
	}
	if modelID == "" {
		log.Fatal("缺少模型配置：设置环境变量 MODEL_ID 或 config.json 的 model_id")
	}
	app.agent = NewAgent(app.bedrock, app.sandbox, modelID)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", app.page("shell.html"))
	mux.HandleFunc("GET /agent", app.page("agent.html"))
	mux.HandleFunc("GET /fs", app.page("index.html"))
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("/login", app.login)
	mux.HandleFunc("POST /api/exec", app.apiExec)
	mux.HandleFunc("POST /api/new-session", app.apiNewSession)
	mux.HandleFunc("GET /api/bucket", app.apiBucket)
	mux.HandleFunc("GET /api/agent/meta", app.apiAgentMeta)
	mux.HandleFunc("POST /api/agent/samples", app.apiAgentSamples)
	mux.HandleFunc("POST /api/agent/upload", app.apiAgentUpload)
	mux.HandleFunc("GET /api/agent/files", app.apiAgentFiles)
	mux.HandleFunc("POST /api/agent/run", app.apiAgentRun)
	mux.HandleFunc("GET /api/agent/job/{id}", app.apiAgentJob)
	mux.HandleFunc("GET /reports/{fs}/{name}", app.reportFile)
	mux.Handle("/ttyd/", proxy)
	mux.Handle("/ttyd", proxy)

	host, port := os.Getenv("HOST"), os.Getenv("PORT")
	if host == "" {
		host = "0.0.0.0"
	}
	if port == "" {
		port = "8080"
	}
	srv := &http.Server{Addr: host + ":" + port, Handler: app.auth(mux), ReadHeaderTimeout: 15 * time.Second}
	log.Printf("listening on %s", srv.Addr)
	log.Fatal(srv.ListenAndServe())
}

// ---------------- 登录鉴权 ----------------

func (a *App) sign(exp string) string {
	m := hmac.New(sha256.New, a.secret)
	m.Write([]byte(exp))
	return hex.EncodeToString(m.Sum(nil))
}

func (a *App) token() string {
	exp := strconv.FormatInt(time.Now().Add(12*time.Hour).Unix(), 10)
	return exp + "." + a.sign(exp)
}

func (a *App) valid(tok string) bool {
	exp, sig, ok := strings.Cut(tok, ".")
	if !ok {
		return false
	}
	n, err := strconv.ParseInt(exp, 10, 64)
	if err != nil || n <= time.Now().Unix() {
		return false
	}
	return hmac.Equal([]byte(sig), []byte(a.sign(exp)))
}

func (a *App) auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/login" || r.URL.Path == "/healthz" {
			next.ServeHTTP(w, r)
			return
		}
		if c, err := r.Cookie(cookieName); err == nil && a.valid(c.Value) {
			next.ServeHTTP(w, r)
			return
		}
		if strings.HasPrefix(r.URL.Path, "/api/") || strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
			return
		}
		http.Redirect(w, r, "/login", http.StatusFound)
	})
}

const loginHTML = `<!doctype html><meta charset=utf-8><title>登录</title>
<style>body{background:#0f1720;color:#d7dee6;font:15px -apple-system,'PingFang SC',sans-serif;display:grid;place-items:center;height:100vh;margin:0}
form{background:#16202b;padding:28px;border:1px solid #2a3644;border-radius:8px;display:grid;gap:12px;width:300px}
input,button{padding:8px;border-radius:4px;border:1px solid #2a3644;background:#000;color:#d7dee6}button{background:#1f6feb;border:0;cursor:pointer}</style>
<form method=post><b>EFS / S3 Files 双挂载演示</b>%ERR%<input type=password name=p placeholder=访问密码 autofocus><button>进入</button></form>`

func (a *App) login(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if r.Method == http.MethodPost {
		p := r.PostFormValue("p")
		if subtle.ConstantTimeCompare([]byte(p), []byte(a.password)) == 1 {
			http.SetCookie(w, &http.Cookie{Name: cookieName, Value: a.token(), Path: "/", HttpOnly: true, Secure: true,
				SameSite: http.SameSiteStrictMode, MaxAge: 12 * 3600})
			http.Redirect(w, r, "/", http.StatusFound)
			return
		}
		time.Sleep(time.Second)
		w.Write([]byte(strings.Replace(loginHTML, "%ERR%", "<span style=color:#f87171>密码不对</span>", 1)))
		return
	}
	w.Write([]byte(strings.Replace(loginHTML, "%ERR%", "", 1)))
}

// ---------------- 页面 ----------------

func (a *App) page(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		b, err := fs.ReadFile(a.static, name)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(b)
	}
}

// ---------------- 沙箱命令行 ----------------

var allowedDirs = map[string]bool{"/mnt/efs": true, "/mnt/s3files": true}

func (a *App) apiExec(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Cmd string `json:"cmd"`
		Cwd string `json:"cwd"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	cmd := truncateRunes(strings.TrimSpace(body.Cmd), 2000)
	if body.Cwd == "" {
		body.Cwd = "/mnt/efs"
	}
	if cmd == "" || !allowedDirs[body.Cwd] {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	res, err := a.sandbox.Exec(r.Context(), cmd, body.Cwd)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (a *App) apiNewSession(w http.ResponseWriter, r *http.Request) {
	sid, ms, err := a.sandbox.Renew(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sessionId": sid, "startMs": ms})
}

func (a *App) apiBucket(w http.ResponseWriter, r *http.Request) {
	out, err := a.s3.ListObjectsV2(r.Context(), &s3.ListObjectsV2Input{
		Bucket: aws.String(a.cfg.S3FBucket), Prefix: aws.String(a.cfg.S3FPrefix), MaxKeys: aws.Int32(200)})
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	objs := []map[string]any{}
	for _, o := range out.Contents {
		objs = append(objs, map[string]any{"key": aws.ToString(o.Key), "size": aws.ToInt64(o.Size),
			"lastModified": aws.ToTime(o.LastModified).UTC().Format("15:04:05")})
	}
	writeJSON(w, http.StatusOK, map[string]any{"bucket": a.cfg.S3FBucket, "prefix": a.cfg.S3FPrefix,
		"now": time.Now().UTC().Format("15:04:05"), "objects": objs})
}

// ---------------- 工具函数 ----------------

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	enc.Encode(v)
}

func truncateRunes(s string, n int) string {
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}
