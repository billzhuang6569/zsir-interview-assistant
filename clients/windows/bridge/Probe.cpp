// Test only. Load the exact DLL, no device registration, no real camera.
#include <windows.h>
#include <dshow.h>
#include <wrl/client.h>
#include <cstdio>
using Microsoft::WRL::ComPtr;
const GUID camera = {0xae0d4d1a,0x4d9d,0x4326,{0xb4,0x5f,0xef,0xac,0x47,0x52,0x30,0xfe}};
struct __declspec(uuid("0579154A-2B53-4994-B0D0-E773148EFF85")) SampleCallback : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE SampleCB(double, IMediaSample*) = 0;
    virtual HRESULT STDMETHODCALLTYPE BufferCB(double, BYTE*, long) = 0;
};
struct Callback : SampleCallback {
    int live=0, black=0, changed=0, invalid=0, prev=-1, gaps=0, pending=0, before=0;
    STDMETHODIMP QueryInterface(REFIID id,void** out) override {
        if (id != IID_IUnknown && id != __uuidof(SampleCallback)) return E_NOINTERFACE;
        *out = this;
        AddRef();
        return S_OK;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return 2; }
    STDMETHODIMP_(ULONG) Release() override { return 1; }
    STDMETHODIMP SampleCB(double, IMediaSample* sample) override {
        BYTE* p = nullptr;
        if (sample->GetActualDataLength()!=1280*720*3 || FAILED(sample->GetPointer(&p))) { ++invalid; return S_OK; }
        auto top = p + 1280*719*3;
        if (!p[0] && !p[1] && !p[2] && !top[0] && !top[1] && !top[2]) {
            ++black;
            if (live) ++pending; else ++before;
        } else if(p[0]==20 && p[2]==220 && top[0]==200 && top[2]==30 && p[1]==top[1]) {
            ++live;
            gaps += pending;
            pending = 0;
            if (prev!=p[1]) ++changed;
            prev=p[1];
        } else {
            if (!invalid) printf("bad frame %d bottom %d %d %d top %d %d %d\\n",live+black,p[0],p[1],p[2],top[0],top[1],top[2]);
            ++invalid;
        }
        return S_OK;
    }
    STDMETHODIMP BufferCB(double,BYTE*,long) override { return E_NOTIMPL; }
};
struct __declspec(uuid("6B652FFF-11FE-4FCE-92AD-0266B5D7C78F")) Grabber : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE SetOneShot(BOOL) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetMediaType(const AM_MEDIA_TYPE*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetConnectedMediaType(AM_MEDIA_TYPE*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetBufferSamples(BOOL) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetCurrentBuffer(long*, long*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetCurrentSample(IMediaSample**) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetCallback(SampleCallback*,long) = 0;
};
#define CHECK(x) do { HRESULT r=(x); if (FAILED(r)) { printf("line %d hr=%08lx\n", __LINE__,r); return 1; } } while(0)
int run(int seconds) {
    Callback monitor;
    HMODULE dll = LoadLibraryW(sizeof(void*) == 8 ? L"ZSirCamera64.dll" : L"ZSirCamera32.dll");
    if (!dll) return 2;
    auto factory = reinterpret_cast<HRESULT(STDAPICALLTYPE*)(REFCLSID,REFIID,void**)>(GetProcAddress(dll,"DllGetClassObject"));
    if (!factory) return 3;
    ComPtr<IClassFactory> cls;
    CHECK(factory(camera,IID_PPV_ARGS(&cls)));
    ComPtr<IBaseFilter> source, grab, sink;
    CHECK(cls->CreateInstance(nullptr,IID_PPV_ARGS(&source)));
    ComPtr<IGraphBuilder> graph;
    CHECK(CoCreateInstance(CLSID_FilterGraph,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&graph)));
    CLSID id;
    CHECK(CLSIDFromString(L"{C1F400A0-3F08-11D3-9F0B-006008039E37}",&id));
    CHECK(CoCreateInstance(id,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&grab)));
    CHECK(CLSIDFromString(L"{C1F400A4-3F08-11D3-9F0B-006008039E37}",&id));
    CHECK(CoCreateInstance(id,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&sink)));
    CHECK(graph->AddFilter(source.Get(), L"Camera"));
    CHECK(graph->AddFilter(grab.Get(), L"Samples"));
    CHECK(graph->AddFilter(sink.Get(), L"Null"));
    ComPtr<Grabber> test;
    CHECK(grab.As(&test));
    CHECK(test->SetCallback(&monitor,0));
    ComPtr<ICaptureGraphBuilder2> builder;
    CHECK(CoCreateInstance(CLSID_CaptureGraphBuilder2,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&builder)));
    CHECK(builder->SetFiltergraph(graph.Get()));
    CHECK(builder->RenderStream(&PIN_CATEGORY_CAPTURE,&MEDIATYPE_Video,source.Get(),grab.Get(),sink.Get()));
    ComPtr<IMediaControl> control;
    CHECK(graph.As(&control));
    CHECK(control->Run());
    Sleep(seconds * 1000);
    CHECK(control->Stop());
    printf("%zu-bit live=%d changed=%d before=%d after=%d gaps=%d invalid=%d\n",sizeof(void*)*8,
           monitor.live,monitor.changed,monitor.before,monitor.pending,monitor.gaps,monitor.invalid);
    return monitor.invalid || monitor.gaps || (seconds>1
        ? monitor.changed<60 || monitor.pending<10
        : monitor.black<10) ? 5 : 0;
}
int main(int argc,char** argv) {
    CHECK(CoInitializeEx(nullptr,COINIT_MULTITHREADED));
    int result=run(argc>1?atoi(argv[1]):1);
    CoUninitialize();
    return result;
}
