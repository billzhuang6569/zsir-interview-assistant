#pragma once
#include <windows.h>
#include <cstdint>

// Matches HdCameraBridge.cs. No camera API, COM calls or blocking writer locks here.
class CameraFrame {
    static constexpr size_t bytes = 1920 * 1080 * 4;
    HANDLE mapping = nullptr;
    const BYTE* view = nullptr;
    ULONGLONG origin = 0;
    ULONGLONG index = 0;

    void close() {
        if (view) UnmapViewOfFile(view);
        if (mapping) CloseHandle(mapping);
        view = nullptr;
        mapping = nullptr;
    }

    bool copy(BYTE* dest) {
        if (!view) {
            mapping = OpenFileMappingW(FILE_MAP_READ, FALSE, L"Local\\ZSir.Camera.HD.v1");
            if (!mapping) return false;
            view = static_cast<const BYTE*>(MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 64 + bytes * 2));
            if (!view) { close(); return false; }
        }
        auto header = reinterpret_cast<const volatile DWORD*>(view);
        DWORD seq = header[0];
        MemoryBarrier();
        DWORD written = header[1];
        if (!seq || GetTickCount() - written > 1000) { close(); return false; }
        auto pixels = view + 64 + (seq & 1) * bytes;
        // Exact 3:2 area weights, top-down BGRA to bottom-up DirectShow BGR24.
        constexpr int stride = 1920 * 4;
        for (int y = 719; y >= 0; --y) {
            auto row = pixels + (y / 2 * 3 + (y & 1) * 2) * stride;
            auto mid = row + ((y & 1) ? -stride : stride);
            for (int x = 0; x < 640; ++x, row += 12, mid += 12, dest += 6) {
                for (int c = 0; c < 3; ++c) {
                    int center = 2 * row[c+4] + mid[c+4] + 4;
                    dest[c] = (4 * row[c] + 2 * mid[c] + center) / 9;
                    dest[c+3] = (4 * row[c+8] + 2 * mid[c+8] + center) / 9;
                }
            }
        }
        MemoryBarrier();
        DWORD after = header[0];
        return after && after - seq <= 1 && header[2] - seq <= 1;
    }
public:
    ~CameraFrame() { close(); }
    void reset() { index = 0; close(); }
    HRESULT fill(IMediaSample* sample) {
        constexpr LONG size = 1280 * 720 * 3;
        BYTE* out = nullptr;
        if (sample->GetSize() < size || FAILED(sample->GetPointer(&out)) || !out) return E_FAIL;
        ULONGLONG now = GetTickCount64();
        if (!index) origin = now;
        ULONGLONG due = origin + index * 1000 / 30;
        if (due > now) Sleep(static_cast<DWORD>(due - now));
        if (now > due + 50) index = (now - origin) * 30 / 1000;
        REFERENCE_TIME start = index * 10000000 / 30, end = (++index) * 10000000 / 30;
        if (!copy(out) && (!view || !copy(out))) ZeroMemory(out, size);
        sample->SetTime(&start, &end);
        sample->SetSyncPoint(TRUE);
        return sample->SetActualDataLength(size);
    }
};
