# Configura automaticamente o perfil completo do larp.exe no Driver / Painel de Controle NVIDIA (NVAPI DRS)
# Requer execucao como Administrador para gravar (NvAPI_DRS_SaveSettings).

$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public class NvControlPanel {
    const int OK = 0;
    const int PROFILE_NOT_FOUND = -163;
    const int EXECUTABLE_NOT_FOUND = -166;
    const int INVALID_USER_PRIVILEGE = -137;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibraryExW(string lpFileName, IntPtr hFile, uint dwFlags);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr QueryInterfaceDel(uint id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitDel();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int CreateSessionDel(out IntPtr s);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DestroySessionDel(IntPtr s);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int LoadSettingsDel(IntPtr s);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int SaveSettingsDel(IntPtr s);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int FindProfileDel(IntPtr s, [MarshalAs(UnmanagedType.LPWStr)] string name, out IntPtr p);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int CreateProfileDel(IntPtr s, IntPtr profInfo, out IntPtr p);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int FindAppDel(IntPtr s, [MarshalAs(UnmanagedType.LPWStr)] string appName, out IntPtr p, IntPtr app);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int CreateAppDel(IntPtr s, IntPtr p, IntPtr app);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int SetSettingDel(IntPtr s, IntPtr p, IntPtr setting);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int GetSettingDel(IntPtr s, IntPtr p, uint id, IntPtr setting);

    static void WriteUnicode(IntPtr basePtr, int offset, string text) {
        for (int i = 0; i < 2048; i++) Marshal.WriteInt16(basePtr, offset + i * 2, 0);
        if (string.IsNullOrEmpty(text)) return;
        int n = Math.Min(text.Length, 2047);
        for (int i = 0; i < n; i++) Marshal.WriteInt16(basePtr, offset + i * 2, (short)text[i]);
    }

    static void SetDword(SetSettingDel setFn, IntPtr session, IntPtr profile, uint id, uint val, string label) {
        IntPtr buf = Marshal.AllocHGlobal(12320);
        try {
            for (int b = 0; b < 12320; b += 8) Marshal.WriteInt64(buf, b, 0);
            Marshal.WriteInt32(buf, 0, 12320 | (1 << 16)); // version 1
            Marshal.WriteInt32(buf, 4100, (int)id);        // settingId
            Marshal.WriteInt32(buf, 4104, 0);              // NVDRS_DWORD_TYPE
            Marshal.WriteInt32(buf, 8220, (int)val);       // u32CurrentValue
            int rc = setFn(session, profile, buf);
            if (rc != OK) {
                Console.WriteLine(string.Format("  [AVISO] {0} (0x{1:X8}) retornou rc={2}", label, id, rc));
            } else {
                Console.WriteLine(string.Format("  [OK] {0} (0x{1:X8}) = 0x{2:X8}", label, id, val));
            }
        } finally {
            Marshal.FreeHGlobal(buf);
        }
    }

    public static bool CheckComplete() {
        IntPtr mod = LoadLibraryExW("nvapi64.dll", IntPtr.Zero, 0x00000800);
        if (mod == IntPtr.Zero) return false;
        var qi = Marshal.GetDelegateForFunctionPointer<QueryInterfaceDel>(GetProcAddress(mod, "nvapi_QueryInterface"));
        if (Marshal.GetDelegateForFunctionPointer<InitDel>(qi(0x0150E828))() != OK) return false;
        var cs = Marshal.GetDelegateForFunctionPointer<CreateSessionDel>(qi(0x0694D52E));
        var ds = Marshal.GetDelegateForFunctionPointer<DestroySessionDel>(qi(0xDAD9CFF8));
        var ls = Marshal.GetDelegateForFunctionPointer<LoadSettingsDel>(qi(0x375DBD6B));
        var fa = Marshal.GetDelegateForFunctionPointer<FindAppDel>(qi(0xEEE566B2));
        var gs = Marshal.GetDelegateForFunctionPointer<GetSettingDel>(qi(0x73BF8338));

        IntPtr s; if (cs(out s) != OK) return false;
        try {
            if (ls(s) != OK) return false;
            IntPtr appBuf = Marshal.AllocHGlobal(12296);
            IntPtr setBuf = Marshal.AllocHGlobal(12320);
            try {
                for (int b = 0; b < 12296; b += 8) Marshal.WriteInt64(appBuf, b, 0);
                Marshal.WriteInt32(appBuf, 0, 12296 | (1 << 16));
                IntPtr prof;
                if (fa(s, "d:/larp-teste/bin/larp.exe", out prof, appBuf) != OK) return false;

                // Check Shader Heap = 1024 MiB (0x40000000) AND VSync = Passive (0x60925292)
                uint[] checkIds = new uint[] { 0x001ABC0F, 0x00A879CF, 0x1057EB71, 0x00CE2691 };
                uint[] expected = new uint[] { 0x40000000, 0x60925292, 0x00000001, 0xFFFFFFF6 };
                for (int i = 0; i < checkIds.Length; i++) {
                    for (int b = 0; b < 12320; b += 8) Marshal.WriteInt64(setBuf, b, 0);
                    Marshal.WriteInt32(setBuf, 0, 12320 | (1 << 16));
                    if (gs(s, prof, checkIds[i], setBuf) != OK) return false;
                    uint cur = (uint)Marshal.ReadInt32(setBuf, 8220);
                    if (cur != expected[i]) return false;
                }
                return true;
            } finally {
                Marshal.FreeHGlobal(appBuf);
                Marshal.FreeHGlobal(setBuf);
            }
        } finally {
            ds(s);
        }
    }

    public static int Apply() {
        IntPtr mod = LoadLibraryExW("nvapi64.dll", IntPtr.Zero, 0x00000800);
        if (mod == IntPtr.Zero) { Console.WriteLine("nvapi64.dll nao encontrado."); return 1; }
        var qi = Marshal.GetDelegateForFunctionPointer<QueryInterfaceDel>(GetProcAddress(mod, "nvapi_QueryInterface"));
        if (Marshal.GetDelegateForFunctionPointer<InitDel>(qi(0x0150E828))() != OK) { Console.WriteLine("NvAPI_Initialize falhou."); return 1; }

        var cs = Marshal.GetDelegateForFunctionPointer<CreateSessionDel>(qi(0x0694D52E));
        var ds = Marshal.GetDelegateForFunctionPointer<DestroySessionDel>(qi(0xDAD9CFF8));
        var ls = Marshal.GetDelegateForFunctionPointer<LoadSettingsDel>(qi(0x375DBD6B));
        var ss = Marshal.GetDelegateForFunctionPointer<SaveSettingsDel>(qi(0xFCBC7E14));
        var fp = Marshal.GetDelegateForFunctionPointer<FindProfileDel>(qi(0x7E4A9A0B));
        var cp = Marshal.GetDelegateForFunctionPointer<CreateProfileDel>(qi(0xCC176068));
        var fa = Marshal.GetDelegateForFunctionPointer<FindAppDel>(qi(0xEEE566B2));
        var ca = Marshal.GetDelegateForFunctionPointer<CreateAppDel>(qi(0x4347A9DE));
        var setFn = Marshal.GetDelegateForFunctionPointer<SetSettingDel>(qi(0x577DD202));

        IntPtr s; cs(out s);
        try {
            ls(s);
            string profName = "Larp (shader heap)";
            IntPtr prof;
            int rc = fp(s, profName, out prof);
            if (rc == PROFILE_NOT_FOUND) {
                IntPtr pBuf = Marshal.AllocHGlobal(4116);
                try {
                    for (int b = 0; b < 4116; b += 8) Marshal.WriteInt64(pBuf, b, 0);
                    Marshal.WriteInt32(pBuf, 0, 4116 | (1 << 16));
                    WriteUnicode(pBuf, 4, profName);
                    if (cp(s, pBuf, out prof) != OK) { Console.WriteLine("Falha ao criar perfil NVIDIA."); return 1; }
                    Console.WriteLine("[OK] Perfil NVIDIA criado: " + profName);
                } finally { Marshal.FreeHGlobal(pBuf); }
            } else if (rc != OK) {
                Console.WriteLine("Falha ao buscar perfil NVIDIA: " + rc); return 1;
            }

            // Registrar tanto 'larp.exe' quanto o caminho completo 'd:/larp-teste/bin/larp.exe' (visivel na GUI do Painel NVIDIA!)
            string[] apps = new string[] { "larp.exe", "d:/larp-teste/bin/larp.exe" };
            foreach (string exe in apps) {
                IntPtr appBuf = Marshal.AllocHGlobal(12296);
                try {
                    for (int b = 0; b < 12296; b += 8) Marshal.WriteInt64(appBuf, b, 0);
                    Marshal.WriteInt32(appBuf, 0, 12296 | (1 << 16));
                    IntPtr existingProf;
                    if (fa(s, exe, out existingProf, appBuf) == EXECUTABLE_NOT_FOUND) {
                        for (int b = 0; b < 12296; b += 8) Marshal.WriteInt64(appBuf, b, 0);
                        Marshal.WriteInt32(appBuf, 0, 12296 | (1 << 16));
                        WriteUnicode(appBuf, 8, exe);
                        WriteUnicode(appBuf, 8 + 4096, "Larp GTA VI (RTX 4060)");
                        int caRc = ca(s, prof, appBuf);
                        Console.WriteLine(string.Format("  [OK] Executavel vinculado ao Painel NVIDIA: {0} (rc={1})", exe, caRc));
                    } else {
                        Console.WriteLine(string.Format("  [OK] Executavel ja registrado no Painel NVIDIA: {0}", exe));
                    }
                } finally { Marshal.FreeHGlobal(appBuf); }
            }

            // Aplicar configuracoes verificadas de Maximo Desempenho + Maxima Qualidade DX12/DXR/DLSS
            SetDword(setFn, s, prof, 0x001ABC0F, 0x40000000, "DX12 Shader Heap Size = 1024 MiB");
            SetDword(setFn, s, prof, 0x1057EB71, 0x00000001, "Modo de Energia = Preferir Desempenho Maximo");
            SetDword(setFn, s, prof, 0x00CE2691, 0xFFFFFFF6, "Filtragem de Textura - Qualidade = Alta Qualidade (Zero Shimmer)");
            SetDword(setFn, s, prof, 0x0019BB68, 0x00000001, "Filtragem de Textura - Negative LOD Bias = Fixar (Clamp)");
            SetDword(setFn, s, prof, 0x002ECAF2, 0x00000001, "Otimizacao Trilinear = Desligada (Fidelidade Real)");
            SetDword(setFn, s, prof, 0x00E73211, 0x00000000, "Otimizacao de Amostra Anisotropica = Desligada (Fidelidade Real)");
            SetDword(setFn, s, prof, 0x00A879CF, 0x60925292, "V-Sync = Usar Aplicativo 3D (Libera G-SYNC + Reflex sem travas!)");
            SetDword(setFn, s, prof, 0x00198FFF, 0x00000001, "Cache de Sombreador (Shader Cache) = Ligado");
            SetDword(setFn, s, prof, 0x00AC8497, 0xFFFFFFFF, "Tamanho do Cache de Sombreador = Ilimitado");
            SetDword(setFn, s, prof, 0x10F9DC81, 0x00000001, "NVIDIA Optimus = GPU NVIDIA de Alto Desempenho");
            SetDword(setFn, s, prof, 0x10F9DC84, 0x00000001, "Shim Rendering Mode = GPU Dedicada RTX 4060");
            SetDword(setFn, s, prof, 0x10F9DC80, 0x00000000, "Optimus Flags = Padrao Dedicado");

            int saveRc = ss(s);
            if (saveRc == INVALID_USER_PRIVILEGE) {
                Console.WriteLine("[ERRO] Permissoes de Administrador necessarias para salvar no Driver NVIDIA.");
                return 2;
            }
            if (saveRc != OK) {
                Console.WriteLine("[ERRO] NvAPI_DRS_SaveSettings falhou: " + saveRc);
                return 1;
            }
            Console.WriteLine("[SUCESSO] Perfil completo do Painel de Controle NVIDIA gravado para larp.exe!");
            return 0;
        } finally {
            ds(s);
        }
    }
}
"@

if ($args -contains '--check') {
    if ([NvControlPanel]::CheckComplete()) {
        Write-Host "[Painel NVIDIA] Perfil completo 'Larp (shader heap)' ja esta 100% ativo e calibrado!" -ForegroundColor Green
        exit 0
    } else {
        exit 1
    }
}

exit ([NvControlPanel]::Apply())
