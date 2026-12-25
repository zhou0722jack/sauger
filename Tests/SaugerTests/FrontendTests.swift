import XCTest
@testable import SaugerCore

final class FrontendTests: XCTestCase {
    func testHTMLModules() throws {
        XCTAssertNil(try Frontend.entry("<script src='main.js'></script>"))
        XCTAssertThrowsError(try Frontend.entry("<script type=module src='//example.org/app.js'></script>"))
        XCTAssertThrowsError(try Frontend.entry("<script type=module src=https://example.org></script>"))
        let markup = """
        <!-- <script type="module" src="/skip.ts"></script> -->
        <div id="app"></div>
        <script src='/src/main.ts' type="module"></script>
        <script TYPE=module>console.log('ready')</script>
        <script>console.log(1)</script>
        """
        let page = try XCTUnwrap(Frontend.entry(markup))
        XCTAssertEqual(page.names,["/src/main.ts","./__sauger_inline_1.js"])
        XCTAssertEqual(page.inline["__sauger_inline_1.js"],"console.log('ready')")
        XCTAssertTrue(page.html.contains("console.log(1)"))
        XCTAssertFalse(page.html.contains("main.ts"))
    }

    #if SAUGER_WASI && canImport(JavaScriptCore)
    func testRealVueCompilerWithTypeScriptAndStyles() throws {
        let input = try XCTUnwrap(Frontend.entry("<script type=module src='/src/main.ts'></script>"))
        let source = """
        <script setup lang="ts">
        import {ref} from "vue"
        const counter = ref<number>(41)
        </script>
        <template><button @click="counter++">{{counter}}</button></template>
        <style scoped>button {color: red}</style>
        """
        let output = try Frontend.bundle(input, files:[
            "src/main.ts":"import {createApp} from 'vue'; import App from './App.vue'; createApp(App).mount('#app')",
            "src/App.vue":source
        ],assets:[])
        XCTAssertTrue(output.code.contains("counter"))
        XCTAssertTrue(output.css.contains("data-v-s0"))
        XCTAssertThrowsError(try Frontend.bundle(input,files:["src/main.ts":"import 'fs'"],assets:[]))
    }

    func testRealReactCompiler() throws {
        let input = try XCTUnwrap(Frontend.entry("<script type=module src='/src/main.tsx'></script>"))
        let output = try Frontend.bundle(input,files:[
            "src/main.tsx":"import {createRoot} from 'react-dom/client'; import App from '@/App'; createRoot(document.getElementById('root')).render(<App />)",
            "src/App.tsx":"import './style.css'; export default function App(){const msg: string = 'React fixture';return <h1>{msg}</h1>}",
            "src/style.css":"h1{color:blue}"
        ],assets:[])
        XCTAssertTrue(output.code.contains("React fixture"))
        XCTAssertTrue(output.css.contains("blue"))
    }
    #endif
}
