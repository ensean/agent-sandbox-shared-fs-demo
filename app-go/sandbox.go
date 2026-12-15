package main

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/bedrockagentcore"
	"github.com/aws/aws-sdk-go-v2/service/bedrockagentcore/types"
)

// Sandbox 管理 Code Interpreter 会话。
// 命令行页面共用一个长会话（1 小时超时，失效后自动重建）；Agent 任务每次单独开一个会话。
type Sandbox struct {
	ci     *bedrockagentcore.Client
	cfg    Config
	mu     sync.Mutex // 串行化命令行页面的会话操作
	shared string     // 命令行页面当前会话 ID
}

func NewSandbox(ci *bedrockagentcore.Client, cfg Config) *Sandbox {
	return &Sandbox{ci: ci, cfg: cfg}
}

// mounts：会话级挂载，EFS 和 S3 Files 同时挂到与 EC2 相同的路径。
func (s *Sandbox) mounts() []types.ToolsFileSystemConfiguration {
	return []types.ToolsFileSystemConfiguration{
		&types.ToolsFileSystemConfigurationMemberEfsConfiguration{Value: types.EfsConfiguration{
			AccessPointArn: aws.String(s.cfg.EFSAPArn), FileSystemArn: aws.String(s.cfg.EFSFSArn), MountPath: aws.String("/mnt/efs")}},
		&types.ToolsFileSystemConfigurationMemberS3FilesConfiguration{Value: types.S3FilesConfiguration{
			AccessPointArn: aws.String(s.cfg.S3FAPArn), FileSystemArn: aws.String(s.cfg.S3FFSArn), MountPath: aws.String("/mnt/s3files")}},
	}
}

// Start 启动一个挂好文件系统的新会话。
func (s *Sandbox) Start(ctx context.Context, timeoutSec int32) (string, error) {
	out, err := s.ci.StartCodeInterpreterSession(ctx, &bedrockagentcore.StartCodeInterpreterSessionInput{
		CodeInterpreterIdentifier: aws.String(s.cfg.CIID),
		SessionTimeoutSeconds:     aws.Int32(timeoutSec),
		FilesystemConfigurations:  s.mounts(),
	})
	if err != nil {
		return "", err
	}
	return aws.ToString(out.SessionId), nil
}

func (s *Sandbox) Stop(sid string) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	_, _ = s.ci.StopCodeInterpreterSession(ctx, &bedrockagentcore.StopCodeInterpreterSessionInput{
		CodeInterpreterIdentifier: aws.String(s.cfg.CIID), SessionId: aws.String(sid)})
}

// ToolResult 是一次 InvokeCodeInterpreter 汇总后的结果。
type ToolResult struct {
	Stdout   string
	Stderr   string
	ExitCode *int32
	IsError  bool
}

// Invoke 调用一个工具并把事件流读完。注意要同时检查结果里的 IsError 和 stream.Err()。
func (s *Sandbox) Invoke(ctx context.Context, sid string, name types.ToolName, args *types.ToolArguments) (*ToolResult, error) {
	out, err := s.ci.InvokeCodeInterpreter(ctx, &bedrockagentcore.InvokeCodeInterpreterInput{
		CodeInterpreterIdentifier: aws.String(s.cfg.CIID), SessionId: aws.String(sid), Name: name, Arguments: args})
	if err != nil {
		return nil, err
	}
	stream := out.GetStream()
	defer stream.Close()
	res := &ToolResult{}
	var so, se strings.Builder
	for ev := range stream.Events() {
		v, ok := ev.(*types.CodeInterpreterStreamOutputMemberResult)
		if !ok {
			continue
		}
		r := v.Value
		if aws.ToBool(r.IsError) {
			res.IsError = true
		}
		if sc := r.StructuredContent; sc != nil {
			so.WriteString(aws.ToString(sc.Stdout))
			se.WriteString(aws.ToString(sc.Stderr))
			if sc.ExitCode != nil {
				res.ExitCode = sc.ExitCode
			}
			continue
		}
		for _, c := range r.Content {
			so.WriteString(aws.ToString(c.Text))
		}
	}
	if err := stream.Err(); err != nil {
		return nil, err
	}
	res.Stdout, res.Stderr = so.String(), se.String()
	return res, nil
}

// ExecResult 与 Python 版 /api/exec 的返回字段一致。
type ExecResult struct {
	Stdout    string `json:"stdout"`
	Stderr    string `json:"stderr"`
	ExitCode  *int32 `json:"exitCode"`
	Ms        int64  `json:"ms"`
	SessionID string `json:"sessionId"`
}

func sessionGone(err error) bool {
	var nf *types.ResourceNotFoundException
	var ve *types.ValidationException
	return errors.As(err, &nf) || errors.As(err, &ve)
}

// Exec 在命令行页面的共享会话里跑一条命令；会话不存在或已过期就重建后重试一次。
func (s *Sandbox) Exec(ctx context.Context, cmd, cwd string) (*ExecResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for attempt := 0; attempt < 2; attempt++ {
		if s.shared == "" {
			sid, err := s.Start(ctx, 3600)
			if err != nil {
				return nil, fmt.Errorf("start session: %w", err)
			}
			s.shared = sid
		}
		t := time.Now()
		r, err := s.Invoke(ctx, s.shared, types.ToolNameExecuteCommand,
			&types.ToolArguments{Command: aws.String("cd " + cwd + " && " + cmd)})
		if err != nil {
			if attempt == 0 && sessionGone(err) {
				s.shared = ""
				continue
			}
			return nil, err
		}
		return &ExecResult{Stdout: truncateRunes(r.Stdout, 20000), Stderr: truncateRunes(r.Stderr, 5000),
			ExitCode: r.ExitCode, Ms: time.Since(t).Milliseconds(), SessionID: s.shared}, nil
	}
	return nil, errors.New("sandbox session unavailable")
}

// Renew 停掉命令行页面的当前会话，换一个全新的（新 microVM）。
func (s *Sandbox) Renew(ctx context.Context) (string, int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.shared != "" {
		s.Stop(s.shared)
		s.shared = ""
	}
	t := time.Now()
	sid, err := s.Start(ctx, 3600)
	if err != nil {
		return "", 0, err
	}
	s.shared = sid
	return sid, time.Since(t).Milliseconds(), nil
}

// RunPython 在指定会话里用 executeCode 跑一段 Python。
func (s *Sandbox) RunPython(ctx context.Context, sid, code string) (*ToolResult, int64, error) {
	t := time.Now()
	r, err := s.Invoke(ctx, sid, types.ToolNameExecuteCode,
		&types.ToolArguments{Language: types.ProgrammingLanguagePython, Code: aws.String(code)})
	return r, time.Since(t).Milliseconds(), err
}
