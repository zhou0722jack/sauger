return function(source, filename, id) {
    function check(errors) {
        if (errors.length) throw new Error(String(errors[0].message || errors[0]));
    }
    const parsed = parse$2(source, {filename, sourceMap:false});
    check(parsed.errors);
    const d = parsed.descriptor;
    const ts = [d.script, d.scriptSetup].some(s => s && s.lang === "ts");
    const scoped = d.styles.some(s => s.scoped);
    if ([d.template,d.script,d.scriptSetup,...d.styles].some(s => s && s.src) ||
        (d.template && d.template.lang && d.template.lang !== "html") ||
        [d.script,d.scriptSetup].some(s => s && s.lang && !["js","ts"].includes(s.lang)) ||
        d.styles.some(s => s.module || (s.lang && s.lang !== "css"))) {
        throw new Error("仅支持内联 HTML、JS、TS 和 CSS，暂不支持预处理器及 CSS Modules");
    }
    const script = d.script || d.scriptSetup
        ? compileScript(d,{id,genDefaultAs:"__sgComponent",sourceMap:false})
        : {content:"const __sgComponent = {};",bindings:{}};
    let code = script.content + "\n";
    if (d.template) {
        const tpl = compileTemplate({id,filename,source:d.template.content,scoped,
            isTS:ts,transformAssetUrls:true,compilerOptions:{bindingMetadata:script.bindings}});
        check(tpl.errors);
        code += tpl.code + "\n__sgComponent.render = render;\n";
    }
    if (scoped) code += "__sgComponent.__scopeId = " + JSON.stringify("data-v-"+id) + ";\n";
    const styles = d.styles.map(s => {
        const style = compileStyle({id:"data-v-"+id,filename,source:s.content,scoped:s.scoped});
        check(style.errors);
        return style.code;
    }).join("\n");
    return JSON.stringify({code:code+"export default __sgComponent;",css:styles});
};
