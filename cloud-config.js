/* ============================================================
   水果大王 · 云版配置
   只需填下面两项，其余不用改。填完保存，刷新页面即可。
   获取方式（Supabase 控制台）：
     Project Settings → API  里能看到
       Project URL        → 形如 https://abcdefgh.supabase.co
       anon public key    → 形如 eyJhbGciOiJIUzI1NiIs... （这是可公开的匿名密钥）
   注意：绝对不要在这里填 service_role key，那是服务端专用秘密，
        放进前端等于把绕过所有防刷规则的权限交给访客。
   ============================================================ */
window.FK_CLOUD = {
  /* 只写项目根地址，末尾不要带 /rest/v1/ —— 代码会自己拼后面的路径 */
  url: 'https://tmobeywjnhfgbahbfjug.supabase.co',
  anonKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InRtb2JleXdqbmhmZ2JhaGJmanVnIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTcyNDY2NzAsImV4cCI6MjExMjgyMjY3MH0.3W27GHaLSONFSbqiWGNbiLB5-E6lb0ei3loHj9YhDDs',
  /* 可选：把站点地址写进 CORS 白名单时用到，一般留空 */
  siteName: '水果大王',
  /* 内置 AI 网关：网页端已经写好，不需要用户输入或确认。
     模型 Key 不放这里（这是公开文件），放在 Supabase Edge Function 的 Secrets 中：
       DASHSCOPE_API_KEY / VISION_MODEL / PICK_MODEL
     model 只用于页面显示；真正的模型名由 Edge Function 环境变量决定。 */
  vision: {
    functionName: 'fruit-ai',
    model: 'qwen3-vl-plus'
  }
};
